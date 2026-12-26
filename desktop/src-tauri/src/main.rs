//! compos desktop shell: a thin Tauri client over the editor daemon.
//!
//! The daemon owns all state (buffers, windows, desktop.etf) and serves any
//! client — this shell, browser tabs, the RPC socket — so the shell's whole
//! job is: make sure a daemon is running, then show a webview on it.
//! Closing the shell leaves the daemon (and your buffers) running.
//!
//! COMPOS_URL points the shell at a daemon (default http://127.0.0.1:4004);
//! a daemon is auto-spawned only for loopback hosts. COMPOS_DIR overrides
//! the checkout the daemon is started from. COMPOS_SPAWN replaces the
//! command that starts the daemon, so the shell can start a release build
//! instead of the dev loop:
//!
//!   COMPOS_URL=http://localhost:4014 \
//!   COMPOS_SPAWN='COMPOS_HOME=~/.compos-rel COMPOS_PORT=4014 \
//!     _build/prod/rel/compos/bin/compos daemon' cargo run
//!
//! COMPOS_HOME names the directory the shell writes daemon.log in.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod drive;
mod shell;

use std::collections::HashMap;
use std::net::{TcpStream, ToSocketAddrs};
use std::path::PathBuf;
use std::process::Command;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use tauri::{LogicalPosition, LogicalSize, Manager, WebviewBuilder, WebviewUrl};
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons};

/// A hard reload: fetch the document and every script and stylesheet
/// with `cache: "reload"`, so the cache holds fresh copies, then reload.
/// The cookies stay, so the daemon sees the same client.
const HARD_RELOAD_JS: &str = r#"
(async () => {
  const urls = [location.href];
  document.querySelectorAll("script[src], link[rel=stylesheet][href]").forEach((el) => {
    const u = el.src || el.href;
    if (u && u.startsWith(location.origin)) urls.push(u);
  });
  await Promise.allSettled(urls.map((u) => fetch(u, { cache: "reload" })));
  location.reload();
})();
"#;

fn daemon_url() -> String {
    // localhost, not 127.0.0.1: origin-checked sockets (the PTY channel)
    // compare the Origin header against the configured host, and the two
    // loopback spellings do not match each other.
    std::env::var("COMPOS_URL").unwrap_or_else(|_| "http://localhost:4004".to_string())
}

/// (host, port) out of an http URL — enough parsing for a health check.
fn host_port(url: &str) -> (String, u16) {
    let rest = url.split("://").nth(1).unwrap_or(url);
    let authority = rest.split('/').next().unwrap_or(rest);
    match authority.split_once(':') {
        Some((h, p)) => (h.to_string(), p.parse().unwrap_or(80)),
        None => (authority.to_string(), 80),
    }
}

fn daemon_up(host: &str, port: u16) -> bool {
    // try EVERY resolved address: localhost resolves to ::1 first on
    // macOS, and the daemon listens on 127.0.0.1 — probing only the
    // first address reported a running daemon as down (and spawned a
    // doomed second one)
    (host, port)
        .to_socket_addrs()
        .map(|mut addrs| {
            addrs.any(|addr| TcpStream::connect_timeout(&addr, Duration::from_millis(300)).is_ok())
        })
        .unwrap_or(false)
}

/// The umbrella checkout. COMPOS_DIR wins; the compile-time fallback (two
/// levels up from this crate) covers dev builds from the repo.
fn project_root() -> PathBuf {
    match std::env::var("COMPOS_DIR") {
        Ok(dir) => PathBuf::from(dir),
        Err(_) => PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."),
    }
}

/// The command that starts a daemon. COMPOS_SPAWN wins; the default is the
/// dev loop, which runs in the foreground and so takes `exec`.
fn spawn_command() -> String {
    std::env::var("COMPOS_SPAWN").unwrap_or_else(|_| "exec mix run --no-halt".to_string())
}

/// The directory the daemon log goes in: the state folder of the home the
/// daemon uses (Compos.Core.default_state_dir).
fn home_dir() -> String {
    if let Ok(dir) = std::env::var("COMPOS_STATE_DIR") {
        return dir;
    }
    let default = format!("{}/.compos", std::env::var("HOME").unwrap_or_default());
    match std::env::var("COMPOS_HOME") {
        Ok(home) if home.trim_end_matches('/') != "~/.compos" && home.trim_end_matches('/') != default => {
            format!("{home}/state")
        }
        _ => std::env::var("XDG_STATE_HOME")
            .map(|d| format!("{d}/compos"))
            .unwrap_or_else(|_| "~/.local/state/compos".to_string()),
    }
}

/// GET PATH from the daemon over plain HTTP/1.0: the body of a 200, else None.
fn http_get(host: &str, port: u16, path: &str) -> Option<Vec<u8>> {
    use std::io::{Read, Write};
    let addr = (host, port).to_socket_addrs().ok()?.next()?;
    let mut s = TcpStream::connect_timeout(&addr, Duration::from_secs(5)).ok()?;
    s.set_read_timeout(Some(Duration::from_secs(10))).ok()?;
    write!(s, "GET {path} HTTP/1.0\r\nHost: {host}\r\n\r\n").ok()?;
    let mut buf = Vec::new();
    s.read_to_end(&mut buf).ok()?;
    let status = buf.split(|b| *b == b'\n').next()?;
    if !status.windows(5).any(|w| w == b" 200 ") {
        return None;
    }
    let body = buf.windows(4).position(|w| w == b"\r\n\r\n")? + 4;
    Some(buf[body..].to_vec())
}

/// Show PNG as the app's Dock and app-switcher icon. Main thread only.
#[cfg(target_os = "macos")]
fn set_dock_icon(png: &[u8]) {
    use objc2::{AllocAnyThread, MainThreadMarker};
    use objc2_app_kit::{NSApplication, NSImage};
    use objc2_foundation::NSData;

    let Some(mtm) = MainThreadMarker::new() else { return };
    let data = NSData::with_bytes(png);
    if let Some(image) = NSImage::initWithData(NSImage::alloc(), &data) {
        unsafe { NSApplication::sharedApplication(mtm).setApplicationIconImage(Some(&image)) };
    }
}

#[cfg(not(target_os = "macos"))]
fn set_dock_icon(_png: &[u8]) {}

fn spawn_daemon() {
    let root = project_root();
    let home = home_dir();
    // same launch shape as the dev loop: log to the state folder's daemon.log, detach
    let script = format!(
        "mkdir -p {home} && {cmd} >> {home}/daemon.log 2>&1",
        home = home,
        cmd = spawn_command()
    );
    let spawned = Command::new("sh")
        .arg("-c")
        .arg(&script)
        .current_dir(&root)
        .spawn();

    if let Err(e) = spawned {
        eprintln!("compos-shell: could not start daemon in {}: {e}", root.display());
    }
}

// --- the native web view ---------------------------------------------------
//
// A browse page shown live (render mode "web") is a real webview here, not
// an iframe: a child of the main window laid over the editor window that
// shows it. No site can refuse it, as a site refuses a frame. The editor
// page drives it through the commands below; it measures the window and
// sends the rect in CSS pixels, which are this window's logical pixels.

/// Each live view: its label, then the URL the editor last gave it and the
/// editor window that holds it. The page navigates on its own; only a new
/// URL from the editor moves it.
#[derive(Default)]
struct WebViews(Mutex<HashMap<String, (String, String)>>);

/// Close the live views of the editor window OWNER: its page is gone.
fn close_views_of(app: &tauri::AppHandle, owner: &str) {
    let labels: Vec<String> = {
        let views = app.state::<WebViews>();
        let mut map = views.0.lock().unwrap();
        let mine: Vec<String> = map.iter().filter(|(_, v)| v.1 == owner).map(|(l, _)| l.clone()).collect();
        for l in &mine {
            map.remove(l);
        }
        mine
    };
    for label in labels {
        if let Some(view) = app.get_webview(&label) {
            let _ = view.close();
        }
    }
}

fn web_label(id: &str) -> String {
    let clean: String = id
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect();
    format!("web-{clean}")
}

fn err<E: std::fmt::Display>(e: E) -> String {
    e.to_string()
}

/// C-g in a web view gives the keyboard back to the editor. The page has no
/// IPC, so it asks by navigating to a scheme the shell catches and cancels.
const RELEASE_SCHEME: &str = "compos-release";
/// What every page compos opens runs first: look like Safari. The shell's own
/// globals go, a call compos wraps reads as native code (mask), and the
/// window.safari Safari has is there. STEALTH_HEAD opens a scope that a body
/// (WEB_INIT_JS, POPUP_INIT_JS) and STEALTH_TAIL close; see stealth().
const STEALTH_HEAD: &str = r#"(() => {
  for (const k of ["__TAURI__", "__TAURI_IIFE__", "__TAURI_PLUGIN_DIALOG__", "__TAURI_INTERNALS__",
                   "__TAURI_METADATA__", "__TAURI_EVENT_PLUGIN_INTERNALS__"]) {
    try { delete window[k]; } catch (_) {}
  }
  const shown = new WeakMap();
  const str = Function.prototype.toString;
  const toString = function toString() { return shown.has(this) ? shown.get(this) : str.call(this); };
  shown.set(toString, str.call(str));
  Object.defineProperty(Function.prototype, "toString", { value: toString, configurable: true, writable: true });
  const mask = (w, o) => {
    shown.set(w, str.call(o));
    Object.defineProperty(w, "name", { value: o.name, configurable: true });
    Object.defineProperty(w, "length", { value: o.length, configurable: true });
    return w;
  };
  if (!("safari" in window)) {
    const pushNotification = { permission: () => ({ permission: "default" }), requestPermission: () => {} };
    window.safari = { pushNotification };
  }
"#;
const STEALTH_TAIL: &str = "\n})();\n";

fn stealth(body: &str) -> String {
    format!("{STEALTH_HEAD}{body}{STEALTH_TAIL}")
}

const WEB_INIT_JS: &str = r#"
  // browser use: count the page's requests in flight, so "settled" means
  // no request pending and no DOM change for a moment (drive.rs, app.js)
  const net = { n: 0, on: new Set() };
  Object.defineProperty(window, "__composNet", { value: net, configurable: true });
  const tell = () => net.on.forEach((f) => f());
  const up = () => { net.n++; tell(); };
  const down = () => { net.n = Math.max(0, net.n - 1); tell(); };
  const f = window.fetch;
  if (f) window.fetch = mask(function (...a) { up(); return f.apply(this, a).finally(down); }, f);
  const send = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = mask(function (...a) {
    up();
    this.addEventListener("loadend", down, { once: true });
    return send.apply(this, a);
  }, send);
  // a page that changes its address itself (pushState) tells the waiters too
  for (const k of ["pushState", "replaceState"]) {
    const h = History.prototype[k];
    History.prototype[k] = mask(function (...a) { const r = h.apply(this, a); tell(); return r; }, h);
  }
  window.addEventListener("popstate", tell);
  window.addEventListener("keydown", (e) => {
    if (e.ctrlKey && !e.metaKey && !e.altKey && (e.key === "g" || e.key === "G")) {
      e.preventDefault();
      e.stopPropagation();
      location.href = "compos-release://focus";
    }
  }, true);
"#;

/// The editor window OWNER takes the keyboard back from its web views.
fn give_back_focus<R: tauri::Runtime>(app: &tauri::AppHandle<R>, owner: &str) {
    if let Some(main) = app.get_webview(owner) {
        let _ = main.set_focus();
        let _ = main.eval("document.getElementById('kb-sink')?.focus()");
    }
}

/// What a web view and its popups call themselves: Safari's own string. The
/// bare WKWebView string has no Version/ and Safari/ tokens, and Google
/// takes it for an embedded app and breaks sign-in (LinkedIn's Continue
/// with Google failed so).
const SAFARI_UA: &str = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15";

static POPUPS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// A window a web view's page asked for: its own native window, wearing the
/// page's title, linked to its opener. WebKit leaves window.close() to the
/// app, which wry ignores; the page's close comes as compos-close:// instead,
/// so a sign-in page that is done closes its window.
const POPUP_INIT_JS: &str = r#"
  const shut = window.close;
  const close = mask(function () { location.href = "compos-close://window"; }, shut);
  try { Object.defineProperty(window, "close", { value: close, configurable: true, writable: true }); }
  catch (_) { window.close = close; }
"#;

fn open_popup(
    app: &tauri::AppHandle,
    url: &tauri::Url,
    features: tauri::webview::NewWindowFeatures,
) -> tauri::webview::NewWindowResponse<tauri::Wry> {
    let n = POPUPS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let blank: tauri::Url = "about:blank".parse().unwrap();
    let label = format!("popup-{n}");
    let closer = app.clone();
    let own = label.clone();
    let built = tauri::WebviewWindowBuilder::new(app, label, WebviewUrl::External(blank))
        .window_features(features)
        .user_agent(SAFARI_UA)
        .on_navigation(move |u| {
            if u.scheme() != "compos-close" {
                return true;
            }
            let app = closer.clone();
            let own = own.clone();
            let _ = closer.run_on_main_thread(move || {
                if let Some(w) = app.get_webview_window(&own) {
                    let _ = w.close();
                }
            });
            false
        })
        .title(url.as_str())
        .on_document_title_changed(|w, title| {
            let _ = w.set_title(&title);
        })
        .build();
    match built {
        Ok(window) => {
            let _ = window.with_webview(|p| unsafe { drive::own_scripts(p.inner(), &stealth(POPUP_INIT_JS)) });
            tauri::webview::NewWindowResponse::Create { window }
        }
        Err(_) => tauri::webview::NewWindowResponse::Deny,
    }
}

/// A view finished loading URL, maybe by its own navigation: remember it as
/// the view's address, so the editor naming it does not load it again, and
/// tell the editor page, so the buffer follows (web-native--loaded!).
fn page_loaded<R: tauri::Runtime>(wv: &tauri::Webview<R>, url: String) {
    let app = wv.app_handle().clone();
    let label = wv.label().to_string();
    let owner = {
        let views = app.state::<WebViews>();
        let mut map = views.0.lock().unwrap();
        let owner = map.get(&label).map(|v| v.1.clone()).unwrap_or_else(|| "main".to_string());
        map.insert(label.clone(), (url.clone(), owner.clone()));
        owner
    };
    let id = label.strip_prefix("web-").unwrap_or(&label).to_string();
    let _ = wv.eval_with_callback("document.title", move |title| {
        if let Some(main) = app.get_webview(&owner) {
            let js = format!(
                "window.nativeWeb && window.nativeWeb.loaded({}, {}, {})",
                serde_json::to_string(&id).unwrap_or_default(),
                serde_json::to_string(&url).unwrap_or_default(),
                if title.is_empty() { "null".to_string() } else { title }
            );
            let _ = main.eval(js);
        }
    });
}

/// Show the view ID at URL over the rect X Y W H, making it the first time.
/// Async: a webview made on the main thread from a sync command deadlocks.
#[tauri::command]
async fn web_show(
    app: tauri::AppHandle,
    caller: tauri::Webview,
    views: tauri::State<'_, WebViews>,
    id: String,
    url: String,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
) -> Result<(), String> {
    let label = web_label(&id);
    let pos = LogicalPosition::new(x, y);
    let size = LogicalSize::new(w.max(1.0), h.max(1.0));
    let parsed: tauri::Url = url.parse().map_err(err)?;
    if let Some(view) = app.get_webview(&label) {
        view.set_position(pos).map_err(err)?;
        view.set_size(size).map_err(err)?;
        view.show().map_err(err)?;
        let mut map = views.0.lock().unwrap();
        if map.get(&label).map(|v| &v.0) != Some(&url) {
            view.navigate(parsed).map_err(err)?;
            // the editor sent it to a new page: the keyboard stays with the
            // editor. Only a click gives a web view the keyboard.
            let _ = caller.set_focus();
            let owner = map.get(&label).map(|v| v.1.clone()).unwrap_or_else(|| caller.label().to_string());
            map.insert(label, (url, owner));
        }
        return Ok(());
    }
    let window = caller.window();
    let owner = caller.label().to_string();
    let focus_owner = owner.clone();
    let handle = app.clone();
    let loads = app.state::<drive::SharedLoads>().inner().clone();
    let popups = app.clone();
    // made blank, so the page loads only once its scripts are compos's alone
    let blank: tauri::Url = "about:blank".parse().unwrap();
    let builder = WebviewBuilder::new(&label, WebviewUrl::External(blank))
        .user_agent(SAFARI_UA)
        // a page's window.open (a Google sign-in, a share dialog) is a real
        // window linked to the page, so the popup can answer its opener
        .on_new_window(move |url, features| open_popup(&popups, &url, features))
        // browser use waits on this to know a page finished loading
        .on_page_load(move |wv, payload| match payload.event() {
            tauri::webview::PageLoadEvent::Started => loads.started(wv.label()),
            tauri::webview::PageLoadEvent::Finished => {
                loads.finished(wv.label());
                if payload.url().as_str() != "about:blank" {
                    page_loaded(&wv, payload.url().to_string());
                }
            }
        })
        .on_navigation(move |u| {
            if u.scheme() == RELEASE_SCHEME {
                give_back_focus(&handle, &focus_owner);
                false
            } else {
                true
            }
        });
    let child = window.add_child(builder, pos, size).map_err(err)?;
    let nav = child.clone();
    child
        .with_webview(move |p| {
            unsafe { drive::own_scripts(p.inner(), &stealth(WEB_INIT_JS)) };
            let _ = nav.navigate(parsed);
        })
        .map_err(err)?;
    views.0.lock().unwrap().insert(label, (url, owner));
    // a new child view takes the keyboard from WebKit: give it back, so
    // an agent that opens a page takes nothing from the user
    let _ = caller.set_focus();
    Ok(())
}

/// Hide the view ID: its window shows something else, or is covered.
#[tauri::command]
async fn web_hide(app: tauri::AppHandle, id: String) -> Result<(), String> {
    if let Some(view) = app.get_webview(&web_label(&id)) {
        view.hide().map_err(err)?;
    }
    Ok(())
}

/// Close the view ID: the editor window that held it is gone.
#[tauri::command]
async fn web_close(
    app: tauri::AppHandle,
    views: tauri::State<'_, WebViews>,
    id: String,
) -> Result<(), String> {
    let label = web_label(&id);
    views.0.lock().unwrap().remove(&label);
    if let Some(view) = app.get_webview(&label) {
        view.close().map_err(err)?;
    }
    Ok(())
}

/// Close every view of the calling window: its editor page loaded afresh
/// and knows none of them.
#[tauri::command]
async fn web_reset(app: tauri::AppHandle, caller: tauri::Webview) -> Result<(), String> {
    close_views_of(&app, caller.label());
    Ok(())
}

/// back, forward or reload in the view ID. Answers the load count before
/// it, so a wait can ask for the load it starts (drive.rs web_settle).
#[tauri::command]
async fn web_go(
    app: tauri::AppHandle,
    loads: tauri::State<'_, drive::SharedLoads>,
    id: String,
    action: String,
) -> Result<u64, String> {
    let seen = loads.count(&web_label(&id));
    let js = match action.as_str() {
        "back" => "history.back()",
        "forward" => "history.forward()",
        "reload" => "location.reload()",
        _ => return Err(format!("unknown action {action}")),
    };
    if let Some(view) = app.get_webview(&web_label(&id)) {
        view.eval(js).map_err(err)?;
    }
    Ok(seen)
}

/// A cookie as Chrome's DevTools gives it (Network.getCookies).
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct CookieIn {
    name: String,
    value: String,
    domain: String,
    path: Option<String>,
    secure: Option<bool>,
    http_only: Option<bool>,
    /// seconds since the epoch; -1 or absent for a session cookie
    expires: Option<f64>,
    same_site: Option<String>,
}

/// Write COOKIES into the cookie store every native web view shares, so a
/// site opens signed in as it is in Chrome. Answers how many it wrote.
#[tauri::command]
async fn web_set_cookies(caller: tauri::Webview, cookies: Vec<CookieIn>) -> Result<usize, String> {
    use tauri::webview::cookie::{time::OffsetDateTime, Cookie, SameSite};
    let main = caller;
    let mut n = 0;
    for c in cookies {
        let mut k = Cookie::new(c.name, c.value);
        k.set_domain(c.domain);
        k.set_path(c.path.unwrap_or_else(|| "/".to_string()));
        k.set_secure(c.secure.unwrap_or(false));
        k.set_http_only(c.http_only.unwrap_or(false));
        if let Some(e) = c.expires.filter(|e| *e > 0.0) {
            if let Ok(t) = OffsetDateTime::from_unix_timestamp(e as i64) {
                k.set_expires(t);
            }
        }
        match c.same_site.as_deref() {
            Some("Strict") => k.set_same_site(SameSite::Strict),
            Some("Lax") => k.set_same_site(SameSite::Lax),
            Some("None") => k.set_same_site(SameSite::None),
            _ => {}
        }
        main.set_cookie(k).map_err(err)?;
        n += 1;
    }
    Ok(n)
}

fn main() {
    let url = daemon_url();
    let (host, port) = host_port(&url);
    let loopback = matches!(host.as_str(), "127.0.0.1" | "localhost" | "[::1]");

    let starting = loopback && !daemon_up(&host, port);
    if starting {
        spawn_daemon();
    }

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        // an editor page that loads in the focused window gets the
        // keyboard: without this the editor takes no key until a click
        .on_page_load(|webview, payload| {
            let label = webview.label().to_string();
            if !shell::is_editor(&label) || payload.event() != tauri::webview::PageLoadEvent::Finished {
                return;
            }
            let app = webview.app_handle().clone();
            if *app.state::<shell::Shell>().focused.lock().unwrap() == label {
                let _ = webview.window().set_focus();
                give_back_focus(&app, &label);
            }
        })
        .manage(WebViews::default())
        .manage(drive::SharedLoads::default())
        .manage(shell::Shell::new(url.clone(), starting, format!("{}/daemon.log", home_dir())))
        .invoke_handler(tauri::generate_handler![
            web_show,
            web_hide,
            web_close,
            web_reset,
            web_go,
            web_set_cookies,
            shell::menu_set,
            shell::window_open,
            shell::daemon_switch,
            drive::web_eval,
            drive::web_popups,
            drive::web_eval_async,
            drive::web_navigate,
            drive::web_settle,
            drive::web_click,
            drive::web_keys,
            drive::web_snapshot
        ])
        // closing an editor window asks first: a stray Cmd-W must not drop
        // it. The daemon keeps running either way.
        .on_window_event(|window, event| {
            let label = window.label().to_string();
            if !shell::is_editor(&label) {
                return;
            }
            match event {
                tauri::WindowEvent::Focused(true) => shell::focus_changed(window.app_handle(), &label),
                tauri::WindowEvent::Destroyed => shell::window_closed(window.app_handle(), &label),
                tauri::WindowEvent::CloseRequested { api, .. } => {
                    api.prevent_close();
                    let w = window.clone();
                    window
                        .dialog()
                        .message("The daemon and your buffers keep running.")
                        .title("Close the compos window?")
                        .parent(window)
                        .buttons(MessageDialogButtons::OkCancelCustom(
                            "Close".to_string(),
                            "Cancel".to_string(),
                        ))
                        .show(move |close| {
                            if close {
                                let _ = w.destroy();
                            }
                        });
                }
                _ => {}
            }
        })
        .on_menu_event(|app, event| shell::on_menu(app, event.id().as_ref()))
        .setup(move |app| {
            let handle = app.handle().clone();
            shell::open_window(&handle, None)?;
            shell::rebuild_menu(&handle)?;
            shell::start_probes(&handle);

            // wait for the daemon, then send the splash window to it
            std::thread::spawn(move || {
                // a dev daemon compiles before it answers: give it three minutes
                let deadline = Instant::now() + Duration::from_secs(180);

                while Instant::now() < deadline {
                    if daemon_up(&host, port) {
                        // give the splash a beat to exist before navigating
                        std::thread::sleep(Duration::from_millis(200));
                        if let Some(w) = handle.get_webview("main") {
                            let _ = w.eval(&format!("location.replace({url:?})"));
                        }
                        // the daemon's logo and name for the Dock and the menu
                        shell::probe(&handle);
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(300));
                }

                if let Some(w) = handle.get_webview("main") {
                    let _ = w.eval(
                        "window.composSplashFailed && window.composSplashFailed()",
                    );
                }
            });

            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running compos shell");
}
