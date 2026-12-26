//! The shell's editor windows, the daemons it knows, and the native menu bar.
//!
//! Each editor window shows one daemon. "main" is the first window; New
//! Window adds "main-2", "main-3", ... on the daemon of the focused window.
//! Switch Daemon moves the focused window to another daemon. The Dock icon
//! and the window title name the daemon of the focused window.
//!
//! The menu bar is the shell's own menus plus the menus the editor page
//! sends (menu_set): the page's menu-bar tree from Scheme. A click on a page
//! item goes back to that page, which runs it with compos-menu-act!.

use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use tauri::ipc::CapabilityBuilder;
use tauri::menu::{
    CheckMenuItem, IconMenuItem, Menu, MenuItem, PredefinedMenuItem, Submenu, HELP_SUBMENU_ID,
    WINDOW_SUBMENU_ID,
};
use tauri::{AppHandle, Manager, WebviewUrl, WebviewWindowBuilder, Wry};

/// The commands the editor page may call: the native web view, the menu.
pub const PAGE_COMMANDS: &[&str] = &[
    "web-show", "web-hide", "web-close", "web-reset", "web-go", "web-set-cookies", "web-eval",
    "web-popups", "web-eval-async", "web-navigate", "web-settle", "web-click", "web-keys",
    "web-snapshot", "menu-set", "window-open", "daemon-switch",
];

/// A daemon the shell can show: its name, URL, whether it answers, its logo.
#[derive(Clone, PartialEq)]
pub struct Daemon {
    pub name: String,
    pub url: String,
    pub up: bool,
    pub icon: Option<Vec<u8>>,
}

/// One menu of the page's menu bar, as the page sends it.
#[derive(serde::Deserialize, Clone)]
pub struct PageMenu {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub items: Vec<PageItem>,
}

/// One row of a page menu: the tree compos-menu-items and menu-bar-menu use.
#[derive(serde::Deserialize, Clone)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum PageItem {
    Item {
        id: String,
        label: String,
        #[serde(default)]
        checked: bool,
    },
    Sep,
    Note {
        label: String,
    },
    Submenu {
        label: String,
        #[serde(default)]
        children: Vec<PageItem>,
    },
}

pub struct Shell {
    /// the daemon the shell started with (COMPOS_URL)
    pub start: String,
    /// the shell started that daemon itself; its log file
    starting: bool,
    log: String,
    pub daemons: Mutex<Vec<Daemon>>,
    /// editor window label -> the URL of its daemon
    pub windows: Mutex<HashMap<String, String>>,
    /// editor window label -> the menus its page sent
    pub menus: Mutex<HashMap<String, Vec<PageMenu>>>,
    /// native menu id -> (editor window label, page item id)
    pub actions: Mutex<HashMap<String, (String, String)>>,
    /// the editor window that last had the focus
    pub focused: Mutex<String>,
    /// the origins the page commands are granted to
    granted: Mutex<Vec<String>>,
    next_window: AtomicUsize,
}

impl Shell {
    pub fn new(start: String, starting: bool, log: String) -> Self {
        Shell {
            start,
            starting,
            log,
            daemons: Mutex::new(Vec::new()),
            windows: Mutex::new(HashMap::new()),
            menus: Mutex::new(HashMap::new()),
            actions: Mutex::new(HashMap::new()),
            focused: Mutex::new("main".to_string()),
            granted: Mutex::new(Vec::new()),
            next_window: AtomicUsize::new(0),
        }
    }
}

/// An editor window, not a popup or a native web view.
pub fn is_editor(label: &str) -> bool {
    label == "main" || label.starts_with("main-")
}

fn hostname() -> &'static str {
    static NAME: OnceLock<String> = OnceLock::new();
    NAME.get_or_init(|| {
        std::process::Command::new("hostname")
            .arg("-s")
            .output()
            .ok()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_lowercase())
            .unwrap_or_default()
    })
}

/// What names one daemon: this Mac under any of its names is one host.
pub fn daemon_key(url: &str) -> (String, u16) {
    let (host, port) = crate::host_port(url);
    let host = host.to_lowercase();
    let me = hostname();
    let local = matches!(host.as_str(), "localhost" | "127.0.0.1" | "[::1]")
        || (!me.is_empty() && (host == me || host.starts_with(&format!("{me}."))));
    (if local { "local".to_string() } else { host }, port)
}

fn expand_home(path: &str, home: &str) -> String {
    if let Some(rest) = path.strip_prefix("~/") {
        format!("{home}/{rest}")
    } else {
        path.to_string()
    }
}

fn daemon_registry_path_from(registry: Option<&str>, xdg_state: Option<&str>, home: &str) -> String {
    if let Some(path) = registry.map(str::trim).filter(|s| !s.is_empty()) {
        return expand_home(path, home);
    }
    let state_base = xdg_state
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| expand_home(s, home))
        .unwrap_or_else(|| format!("{home}/.local/state"));
    format!("{state_base}/compos/daemons.json")
}

/// The shared daemon registry: COMPOS_DAEMON_REGISTRY, else
/// $XDG_STATE_HOME/compos/daemons.json, else ~/.local/state/compos/daemons.json.
fn daemon_registry_path() -> String {
    let home = std::env::var("HOME").unwrap_or_default();
    let registry = std::env::var("COMPOS_DAEMON_REGISTRY").ok();
    let xdg_state = std::env::var("XDG_STATE_HOME").ok();
    daemon_registry_path_from(registry.as_deref(), xdg_state.as_deref(), &home)
}

/// The daemons to offer: the start daemon, the entries in the shared daemon
/// registry, then COMPOS_REMOTES ("name=url,name=url"). One daemon under two
/// URLs is listed once, under the start URL when it is the start daemon.
fn known_daemons(start: &str) -> Vec<(String, String)> {
    let file = daemon_registry_path();
    let remotes = std::env::var("COMPOS_REMOTES").ok();
    known_daemons_from(start, &file, remotes.as_deref())
}

fn known_daemons_from(start: &str, registry_file: &str, remotes: Option<&str>) -> Vec<(String, String)> {
    let mut rows: Vec<(String, String)> = Vec::new();
    if let Ok(text) = std::fs::read_to_string(registry_file) {
        if let Ok(serde_json::Value::Array(list)) = serde_json::from_str::<serde_json::Value>(&text) {
            for d in list {
                if let (Some(name), Some(url)) = (d["name"].as_str(), d["url"].as_str()) {
                    let name = name.trim_start_matches('.');
                    rows.push((if name.is_empty() { "compos" } else { name }.to_string(), url.to_string()));
                }
            }
        }
    }
    if let Some(remotes) = remotes {
        for part in remotes.split(',') {
            if let Some((name, url)) = part.trim().split_once('=') {
                rows.push((name.trim().to_string(), url.trim().to_string()));
            }
        }
    }
    let start_key = daemon_key(start);
    let mut out: Vec<(String, String)> = Vec::new();
    if !rows.iter().any(|(_, u)| daemon_key(u) == start_key) {
        out.push((crate::host_port(start).0, start.to_string()));
    }
    for (name, url) in rows {
        let url = if daemon_key(&url) == start_key { start.to_string() } else { url };
        if !out.iter().any(|(_, u)| daemon_key(u) == daemon_key(&url)) {
            out.push((name, url));
        }
    }
    out
}

/// Ask every known daemon whether it answers, and fetch the logo of each
/// that does. Rebuild the menu when anything changed.
pub fn probe(app: &AppHandle) {
    let shell = app.state::<Shell>();
    let old = shell.daemons.lock().unwrap().clone();
    let mut new = Vec::new();
    for (name, url) in known_daemons(&shell.start) {
        let (host, port) = crate::host_port(&url);
        let up = crate::daemon_up(&host, port);
        let before = old.iter().find(|d| daemon_key(&d.url) == daemon_key(&url));
        let icon = match before.and_then(|d| d.icon.clone()) {
            Some(icon) => Some(icon),
            None if up => crate::http_get(&host, port, "/logo/icon.png"),
            None => None,
        };
        new.push(Daemon { name, url, up, icon });
    }
    if new != old {
        *shell.daemons.lock().unwrap() = new;
        let handle = app.clone();
        let _ = app.run_on_main_thread(move || {
            let _ = rebuild_menu(&handle);
            sync_window_titles(&handle);
            show_focused_daemon(&handle);
        });
    }
}

/// Probe the daemons now, and again every 20 seconds.
pub fn start_probes(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || loop {
        probe(&app);
        std::thread::sleep(Duration::from_secs(20));
    });
}

/// The name of the daemon at URL, as the menu lists it.
pub fn daemon_name(app: &AppHandle, url: &str) -> String {
    let key = daemon_key(url);
    app.state::<Shell>()
        .daemons
        .lock()
        .unwrap()
        .iter()
        .find(|d| daemon_key(&d.url) == key)
        .map(|d| d.name.clone())
        .or_else(|| {
            // before the first probe: the name the daemon list gives it
            let start = app.state::<Shell>().start.clone();
            known_daemons(&start).into_iter().find(|(_, u)| daemon_key(u) == key).map(|(n, _)| n)
        })
        .unwrap_or_else(|| {
            let (host, port) = crate::host_port(url);
            format!("{host}:{port}")
        })
}

fn window_daemon(app: &AppHandle, label: &str) -> String {
    let shell = app.state::<Shell>();
    let url = shell.windows.lock().unwrap().get(label).cloned();
    url.unwrap_or_else(|| shell.start.clone())
}

/// The title of an editor window is its daemon's name. When the shell only
/// knows host:port and the page announces a daemon name, use that name.
fn window_title(name: &str, page: &str) -> String {
    let page = page.trim();
    if name.contains(':') && !page.is_empty() && page != "compos" {
        page.to_string()
    } else {
        name.to_string()
    }
}

/// Update every open editor window's title to match its daemon's name.
fn sync_window_titles(app: &AppHandle) {
    let windows: Vec<(String, String)> = app
        .state::<Shell>()
        .windows
        .lock()
        .unwrap()
        .iter()
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    for (label, url) in windows {
        if let Some(w) = app.get_window(&label) {
            let _ = w.set_title(&daemon_name(app, &url));
        }
    }
}

/// Grant the page commands to the editor pages from URL's origin.
pub fn grant(app: &AppHandle, url: &str) -> tauri::Result<()> {
    let shell = app.state::<Shell>();
    let origin = format!("{}/*", url.trim_end_matches('/'));
    let mut granted = shell.granted.lock().unwrap();
    if granted.contains(&origin) {
        return Ok(());
    }
    let mut cap = CapabilityBuilder::new(format!("native-web-{}", granted.len()))
        .windows(["main", "main-*"])
        .remote(origin.clone());
    if granted.is_empty() {
        cap = cap
            .remote("http://localhost:*/*".to_string())
            .remote("http://127.0.0.1:*/*".to_string());
    }
    for cmd in PAGE_COMMANDS {
        cap = cap.permission(format!("allow-{cmd}"));
    }
    app.add_capability(cap)?;
    granted.push(origin);
    Ok(())
}

/// Every editor page in the shell. WebKit opens its context menu on
/// Ctrl-Return, a key the editor binds (C-RET): the key has no default
/// action, and a context menu right after it is cancelled. A right-click
/// still opens one.
const EDITOR_INIT_JS: &str = r#"
(() => {
  let ctrlReturn = 0;
  window.addEventListener("keydown", (e) => {
    // no default action: WebKit's is the context menu. The editor's own
    // handlers still see the key, and none of them reads defaultPrevented.
    if (e.key === "Enter" && e.ctrlKey) { ctrlReturn = performance.now(); e.preventDefault(); }
  }, true);
  window.addEventListener("contextmenu", (e) => {
    if (performance.now() - ctrlReturn < 1000) e.preventDefault();
  }, true);
})();
"#;

/// Open an editor window on the daemon at URL. Without URL it is the first
/// window: it shows the splash until the start daemon answers.
pub fn open_window(app: &AppHandle, url: Option<&str>) -> Result<String, String> {
    let shell = app.state::<Shell>();
    let n = shell.next_window.fetch_add(1, Ordering::Relaxed);
    let label = if n == 0 { "main".to_string() } else { format!("main-{}", n + 1) };
    let daemon = url.map(str::to_string).unwrap_or_else(|| shell.start.clone());
    grant(app, &daemon).map_err(crate::err)?;
    let target = match url {
        Some(u) => WebviewUrl::External(u.parse().map_err(crate::err)?),
        None => WebviewUrl::App("splash.html".into()),
    };
    shell.windows.lock().unwrap().insert(label.clone(), daemon.clone());
    let titles = app.clone();
    let (host, port) = crate::host_port(&daemon);
    // the splash names the daemon it waits for (ui/splash.html)
    let splash = serde_json::json!({
        "name": daemon_name(app, &daemon),
        "address": format!("{host}:{port}"),
        "starting": url.is_none() && shell.starting,
        "log": shell.log,
    });
    WebviewWindowBuilder::new(app, &label, target)
        .initialization_script(format!("window.__composSplash = {splash};"))
        .initialization_script(EDITOR_INIT_JS)
        .title(daemon_name(app, &daemon))
        .inner_size(1280.0, 860.0)
        .min_inner_size(480.0, 320.0)
        .on_document_title_changed(move |w, title| {
            let name = daemon_name(&titles, &window_daemon(&titles, w.label()));
            let _ = w.set_title(&window_title(&name, &title));
        })
        .build()
        .map_err(crate::err)?;
    Ok(label)
}

/// Move the editor window LABEL to the daemon at URL.
pub fn switch_daemon(app: &AppHandle, label: &str, url: &str) {
    if grant(app, url).is_err() {
        return;
    }
    let shell = app.state::<Shell>();
    shell.windows.lock().unwrap().insert(label.to_string(), url.to_string());
    shell.menus.lock().unwrap().remove(label);
    crate::close_views_of(app, label);
    if let Some(w) = app.get_webview(label) {
        let _ = w.eval(format!("location.replace({})", serde_json::to_string(url).unwrap_or_default()));
    }
    if let Some(w) = app.get_window(label) {
        let _ = w.set_title(&daemon_name(app, url));
    }
    let _ = rebuild_menu(app);
    show_focused_daemon(app);
}

/// The Dock icon is the logo of the daemon of the focused window.
pub fn show_focused_daemon(app: &AppHandle) {
    let shell = app.state::<Shell>();
    let focused = shell.focused.lock().unwrap().clone();
    let key = daemon_key(&window_daemon(app, &focused));
    let icon = shell
        .daemons
        .lock()
        .unwrap()
        .iter()
        .find(|d| daemon_key(&d.url) == key)
        .and_then(|d| d.icon.clone());
    if let Some(png) = icon {
        crate::set_dock_icon(&png);
    }
}

/// An editor window took the focus: its menus and its daemon's logo show.
pub fn focus_changed(app: &AppHandle, label: &str) {
    let shell = app.state::<Shell>();
    {
        let mut focused = shell.focused.lock().unwrap();
        if *focused == label {
            return;
        }
        *focused = label.to_string();
    }
    let _ = rebuild_menu(app);
    show_focused_daemon(app);
}

/// An editor window closed: forget its daemon and its menus.
pub fn window_closed(app: &AppHandle, label: &str) {
    let shell = app.state::<Shell>();
    shell.windows.lock().unwrap().remove(label);
    shell.menus.lock().unwrap().remove(label);
    crate::close_views_of(app, label);
}

/// Open a new editor window on URL in this process.
#[tauri::command]
pub fn window_open(app: AppHandle, url: String) -> Result<String, String> {
    open_window(&app, Some(&url))
}

/// Move this editor window to the daemon at URL, updating title, menu, and Dock icon.
#[tauri::command]
pub fn daemon_switch(app: AppHandle, webview: tauri::Webview, url: String) {
    let label = webview.window().label().to_string();
    switch_daemon(&app, &label, &url);
}

/// The page of an editor window sends its menu bar.
#[tauri::command]
pub fn menu_set(app: AppHandle, webview: tauri::Webview, menus: Vec<PageMenu>) {
    let label = webview.window().label().to_string();
    let shell = app.state::<Shell>();
    let mut daemon_changed = false;
    if let Ok(url) = webview.url() {
        let current = url.to_string();
        if current.starts_with("http://") || current.starts_with("https://") {
            let mut wins = shell.windows.lock().unwrap();
            let prev = wins.get(&label).cloned();
            if prev.as_deref().map(daemon_key) != Some(daemon_key(&current)) {
                wins.insert(label.clone(), current);
                daemon_changed = true;
            }
        }
    }
    shell.menus.lock().unwrap().insert(label.clone(), menus);
    let is_focused = *shell.focused.lock().unwrap() == label;
    if is_focused || daemon_changed {
        let handle = app.clone();
        let title_label = label.clone();
        let _ = app.run_on_main_thread(move || {
            if daemon_changed {
                if let Some(w) = handle.get_window(&title_label) {
                    let url = window_daemon(&handle, &title_label);
                    let _ = w.set_title(&daemon_name(&handle, &url));
                }
            }
            if is_focused {
                let _ = rebuild_menu(&handle);
                if daemon_changed {
                    show_focused_daemon(&handle);
                }
            }
        });
    }
}

type Actions = HashMap<String, (String, String)>;

fn add_items(
    app: &AppHandle,
    into: &Submenu<Wry>,
    items: &[PageItem],
    window: &str,
    actions: &mut Actions,
) -> tauri::Result<()> {
    for it in items {
        match it {
            PageItem::Item { id, label, checked } => {
                let native = format!("page:{}", actions.len());
                actions.insert(native.clone(), (window.to_string(), id.clone()));
                if *checked {
                    into.append(&CheckMenuItem::with_id(app, &native, label, true, true, None::<&str>)?)?;
                } else {
                    into.append(&MenuItem::with_id(app, &native, label, true, None::<&str>)?)?;
                }
            }
            PageItem::Sep => into.append(&PredefinedMenuItem::separator(app)?)?,
            PageItem::Note { label } => into.append(&MenuItem::new(app, label, false, None::<&str>)?)?,
            PageItem::Submenu { label, children } => {
                let sub = Submenu::new(app, label, true)?;
                add_items(app, &sub, children, window, actions)?;
                into.append(&sub)?;
            }
        }
    }
    Ok(())
}

/// The page menu ID of the focused window, after a separator, into INTO.
fn add_page_menu(
    app: &AppHandle,
    into: &Submenu<Wry>,
    page: &[PageMenu],
    id: &str,
    window: &str,
    actions: &mut Actions,
) -> tauri::Result<()> {
    if let Some(m) = page.iter().find(|m| m.id == id) {
        if !m.items.is_empty() {
            into.append(&PredefinedMenuItem::separator(app)?)?;
            add_items(app, into, &m.items, window, actions)?;
        }
    }
    Ok(())
}

/// Build the menu bar for the focused editor window.
pub fn rebuild_menu(app: &AppHandle) -> tauri::Result<()> {
    let shell = app.state::<Shell>();
    let focused = shell.focused.lock().unwrap().clone();
    let page = shell.menus.lock().unwrap().get(&focused).cloned().unwrap_or_default();
    let current = daemon_key(&window_daemon(app, &focused));
    let daemons = shell.daemons.lock().unwrap().clone();
    let mut actions = Actions::new();
    let sep = || PredefinedMenuItem::separator(app);

    // compos: Switch Daemon lists each daemon with its logo
    let switch = Submenu::new(app, "Switch Daemon", true)?;
    for (i, d) in daemons.iter().enumerate() {
        let here = daemon_key(&d.url) == current;
        let (host, port) = crate::host_port(&d.url);
        let state = if here { "  (this window)" } else if d.up { "" } else { "  (not running)" };
        let label = format!("{}  {host}:{port}{state}", d.name);
        let icon = d.icon.as_deref().and_then(|b| tauri::image::Image::from_bytes(b).ok());
        let item = IconMenuItem::with_id(app, format!("daemon:{i}"), label, d.up && !here, icon, None::<&str>)?;
        switch.append(&item)?;
    }
    let app_menu = Submenu::with_items(
        app,
        "compos",
        true,
        &[
            &PredefinedMenuItem::about(app, None, None)?,
            &sep()?,
            &switch,
            &sep()?,
            &PredefinedMenuItem::services(app, None)?,
            &sep()?,
            &PredefinedMenuItem::hide(app, None)?,
            &PredefinedMenuItem::hide_others(app, None)?,
            &PredefinedMenuItem::show_all(app, None)?,
            &sep()?,
            &PredefinedMenuItem::quit(app, None)?,
        ],
    )?;

    let file = Submenu::new(app, "File", true)?;
    file.append(&PredefinedMenuItem::close_window(app, None)?)?;
    add_page_menu(app, &file, &page, "file", &focused, &mut actions)?;

    // the system clipboard items first: the web view needs them for
    // Cmd-C and Cmd-V, and the page's copy handler runs behind them
    let edit = Submenu::with_items(
        app,
        "Edit",
        true,
        &[
            &PredefinedMenuItem::undo(app, None)?,
            &PredefinedMenuItem::redo(app, None)?,
            &sep()?,
            &PredefinedMenuItem::cut(app, None)?,
            &PredefinedMenuItem::copy(app, None)?,
            &PredefinedMenuItem::paste(app, None)?,
            &PredefinedMenuItem::select_all(app, None)?,
        ],
    )?;
    add_page_menu(app, &edit, &page, "edit", &focused, &mut actions)?;

    let menu = Menu::with_items(app, &[&app_menu, &file, &edit])?;

    // the page's other menus, in the order the page gave them
    for m in page.iter().filter(|m| !matches!(m.id.as_str(), "file" | "edit" | "help")) {
        let sub = Submenu::new(app, &m.label, true)?;
        add_items(app, &sub, &m.items, &focused, &mut actions)?;
        menu.append(&sub)?;
    }

    // Cmd-R re-reads the page; Cmd-Shift-R first fetches the page and its
    // scripts and styles past the cache. The editor claims no Cmd-R chord.
    let view = Submenu::with_items(
        app,
        "View",
        true,
        &[
            &MenuItem::with_id(app, "shell:reload", "Reload", true, Some("CmdOrCtrl+R"))?,
            &MenuItem::with_id(app, "shell:hard-reload", "Hard Reload", true, Some("CmdOrCtrl+Shift+R"))?,
            &sep()?,
            &PredefinedMenuItem::fullscreen(app, None)?,
        ],
    )?;
    let new_window_on = Submenu::new(app, "New Window on", true)?;
    for (i, d) in daemons.iter().enumerate() {
        let (host, port) = crate::host_port(&d.url);
        let state = if d.up { "" } else { "  (not running)" };
        let label = format!("{}  {host}:{port}{state}", d.name);
        let icon = d.icon.as_deref().and_then(|b| tauri::image::Image::from_bytes(b).ok());
        let item = IconMenuItem::with_id(app, format!("new-window:{i}"), label, d.up, icon, None::<&str>)?;
        new_window_on.append(&item)?;
    }
    let window = Submenu::with_id_and_items(
        app,
        WINDOW_SUBMENU_ID,
        "Window",
        true,
        &[
            &MenuItem::with_id(app, "shell:new-window", "New Window", true, Some("CmdOrCtrl+N"))?,
            &new_window_on,
            &sep()?,
            &PredefinedMenuItem::minimize(app, None)?,
            &PredefinedMenuItem::maximize(app, None)?,
        ],
    )?;
    let help = Submenu::with_id(app, HELP_SUBMENU_ID, "Help", true)?;
    if let Some(m) = page.iter().find(|m| m.id == "help") {
        add_items(app, &help, &m.items, &focused, &mut actions)?;
    }
    menu.append(&view)?;
    menu.append(&window)?;
    menu.append(&help)?;

    app.set_menu(menu)?;
    *shell.actions.lock().unwrap() = actions;
    Ok(())
}

/// A menu item was chosen.
pub fn on_menu(app: &AppHandle, id: &str) {
    let shell = app.state::<Shell>();
    let focused = shell.focused.lock().unwrap().clone();
    let page_action = shell.actions.lock().unwrap().get(id).cloned();
    if let Some((window, item)) = page_action {
        if let Some(w) = app.get_webview(&window) {
            let _ = w.eval(format!(
                "window.dispatchEvent(new CustomEvent('compos-native-menu', {{ detail: {} }}))",
                serde_json::to_string(&item).unwrap_or_default()
            ));
        }
        return;
    }
    match id {
        "shell:new-window" => {
            let url = window_daemon(app, &focused);
            let _ = open_window(app, Some(&url));
        }
        "shell:reload" => {
            if let Some(w) = app.get_webview(&focused) {
                let _ = w.eval("location.reload()");
            }
        }
        "shell:hard-reload" => {
            if let Some(w) = app.get_webview(&focused) {
                let _ = w.eval(crate::HARD_RELOAD_JS);
            }
        }
        _ => {
            if let Some(i) = id.strip_prefix("daemon:").and_then(|n| n.parse::<usize>().ok()) {
                let url = shell.daemons.lock().unwrap().get(i).map(|d| d.url.clone());
                if let Some(url) = url {
                    switch_daemon(app, &focused, &url);
                }
            } else if let Some(i) = id.strip_prefix("new-window:").and_then(|n| n.parse::<usize>().ok()) {
                let url = shell.daemons.lock().unwrap().get(i).map(|d| d.url.clone());
                if let Some(url) = url {
                    let _ = open_window(app, Some(&url));
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registry_path_prefers_env_then_xdg_then_local_state() {
        assert_eq!(
            daemon_registry_path_from(Some("~/custom/daemons.json"), Some("/xdg"), "/Users/test"),
            "/Users/test/custom/daemons.json"
        );
        assert_eq!(
            daemon_registry_path_from(None, Some("/var/state"), "/Users/test"),
            "/var/state/compos/daemons.json"
        );
        assert_eq!(
            daemon_registry_path_from(Some("  "), Some(""), "/Users/test"),
            "/Users/test/.local/state/compos/daemons.json"
        );
    }

    #[test]
    fn window_title_uses_daemon_name() {
        assert_eq!(window_title("dev", "compos"), "dev");
        assert_eq!(window_title("vidura@vidura", "vidura"), "vidura@vidura");
        assert_eq!(window_title("localhost:4104", "dev"), "dev");
        assert_eq!(window_title("localhost:4104", "compos"), "localhost:4104");
    }

    #[test]
    fn known_daemons_reads_registry_entries_including_remotes() {
        let path = std::env::temp_dir().join(format!("compos-shell-test-{}.json", std::process::id()));
        std::fs::write(
            &path,
            r#"[{"name":"dev","url":"http://localhost:4104"},{"name":"vidura@vidura","url":"http://vidura:4004"}]
"#,
        )
        .unwrap();
        let list = known_daemons_from("http://localhost:4104", path.to_str().unwrap(), None);
        let _ = std::fs::remove_file(&path);
        assert_eq!(
            list,
            vec![
                ("dev".to_string(), "http://localhost:4104".to_string()),
                ("vidura@vidura".to_string(), "http://vidura:4004".to_string()),
            ]
        );
    }
}
