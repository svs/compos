//! Browser use for the native web views: what an agent needs to drive a page
//! without the Chrome extension. The editor page calls these commands on the
//! agent's behalf and hands the answers back to Scheme.
//!
//! Input is native: a click is an NSEvent mouse down and up sent to the
//! WKWebView, a key an NSEvent key down and up, so the page sees trusted
//! events, as it does from the user. The cursor does not move.

use std::collections::HashMap;
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use tauri::{AppHandle, Manager, Webview};

/// Each view's load state, so a command can wait for a page to finish
/// loading. Waiting is on the condvar the page-load handler notifies.
#[derive(Default)]
pub struct Loads {
    state: Mutex<HashMap<String, (bool, u64)>>, // label -> (loading, loads started)
    changed: Condvar,
    // scripts running in a view's page: a new load ends them, since the page
    // they run in is gone or frozen in the back-forward cache
    running: Mutex<HashMap<String, Vec<mpsc::Sender<Result<String, String>>>>>,
}

pub const PAGE_LEFT: &str = "page-left";

impl Loads {
    fn watch(&self, label: &str, tx: mpsc::Sender<Result<String, String>>) {
        self.running.lock().unwrap().entry(label.to_string()).or_default().push(tx);
    }

    pub fn started(&self, label: &str) {
        if let Some(txs) = self.running.lock().unwrap().remove(label) {
            for tx in txs {
                let _ = tx.send(Err(PAGE_LEFT.to_string()));
            }
        }
        let mut s = self.state.lock().unwrap();
        let e = s.entry(label.to_string()).or_insert((false, 0));
        e.0 = true;
        e.1 += 1;
        self.changed.notify_all();
    }

    pub fn finished(&self, label: &str) {
        let mut s = self.state.lock().unwrap();
        s.entry(label.to_string()).or_insert((false, 0)).0 = false;
        self.changed.notify_all();
    }

    /// how many loads LABEL started so far
    pub fn count(&self, label: &str) -> u64 {
        self.snapshot(label).1
    }

    fn snapshot(&self, label: &str) -> (bool, u64) {
        *self.state.lock().unwrap().get(label).unwrap_or(&(false, 0))
    }

    /// Wait until LABEL is not loading: first up to START for a load that
    /// began after SEEN, then up to SETTLE for it to finish.
    fn settle(&self, label: &str, seen: u64, start: Duration, settle: Duration) {
        let mut s = self.state.lock().unwrap();
        let begin = Instant::now();
        loop {
            let (loading, n) = *s.get(label).unwrap_or(&(false, 0));
            if loading {
                break;
            }
            if n > seen || begin.elapsed() >= start {
                return;
            }
            let left = start - begin.elapsed();
            s = self.changed.wait_timeout(s, left).unwrap().0;
        }
        let begin = Instant::now();
        loop {
            let (loading, _) = *s.get(label).unwrap_or(&(false, 0));
            if !loading || begin.elapsed() >= settle {
                return;
            }
            let left = settle - begin.elapsed();
            s = self.changed.wait_timeout(s, left).unwrap().0;
        }
    }
}

pub type SharedLoads = Arc<Loads>;

/// ID names a web view of a window (web-N), or a popup a page opened
/// (popup-N), which is driven by its own label.
fn view(app: &AppHandle, id: &str) -> Result<Webview, String> {
    let label = if id.starts_with("popup-") { id.to_string() } else { crate::web_label(id) };
    app.get_webview(&label)
        .ok_or_else(|| format!("no native view {id}"))
}

/// Run a closure on the WKWebView on the main thread and wait for its answer.
async fn on_wk<T: Send + 'static>(
    view: &Webview,
    f: impl FnOnce(*mut std::ffi::c_void) -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
    let (tx, rx) = mpsc::channel();
    view.with_webview(move |pw| {
        let _ = tx.send(f(pw.inner()));
    })
    .map_err(crate::err)?;
    tauri::async_runtime::spawn_blocking(move || {
        rx.recv_timeout(Duration::from_secs(10))
            .map_err(|_| "the view did not answer".to_string())?
    })
    .await
    .map_err(crate::err)?
}

/// The popups pages opened, still open: (label, url) each.
#[tauri::command]
pub async fn web_popups(app: AppHandle) -> Result<Vec<(String, String)>, String> {
    Ok(app
        .webviews()
        .into_iter()
        .filter(|(l, _)| l.starts_with("popup-"))
        .map(|(l, w)| (l, w.url().map(|u| u.to_string()).unwrap_or_default()))
        .collect())
}

/// Evaluate JS in view ID; answers its value as JSON text.
#[tauri::command]
pub async fn web_eval(app: AppHandle, id: String, js: String) -> Result<String, String> {
    let view = view(&app, &id)?;
    let (tx, rx) = mpsc::channel();
    view.eval_with_callback(js, move |json| {
        let _ = tx.send(json);
    })
    .map_err(crate::err)?;
    tauri::async_runtime::spawn_blocking(move || {
        rx.recv_timeout(Duration::from_secs(30))
            .map_err(|_| "the page did not answer".to_string())
    })
    .await
    .map_err(crate::err)?
}

/// Run BODY, the body of an async function, in view ID's page and answer
/// what it returns as JSON text. It may await: a wait for an element or for
/// the page to settle is a promise the page resolves, not a poll. An
/// exception comes back as the error.
#[tauri::command]
pub async fn web_eval_async(
    app: AppHandle,
    loads: tauri::State<'_, SharedLoads>,
    id: String,
    body: String,
    ms: Option<u64>,
) -> Result<String, String> {
    let view = view(&app, &id)?;
    let wrapped = format!(
        "try {{ const __v = await (async () => {{ {body}\n }})(); \
         return JSON.stringify({{ ok: true, v: __v === undefined ? null : __v }}); }} \
         catch (e) {{ return JSON.stringify({{ ok: false, v: String((e && e.message) || e) }}); }}"
    );
    let (tx, rx) = mpsc::channel::<Result<String, String>>();
    loads.watch(&crate::web_label(&id), tx.clone());
    #[cfg(target_os = "macos")]
    view.with_webview(move |pw| unsafe { native::call_async(pw.inner(), &wrapped, tx) })
        .map_err(crate::err)?;
    let ms = ms.unwrap_or(30_000);
    let out = tauri::async_runtime::spawn_blocking(move || {
        rx.recv_timeout(Duration::from_millis(ms))
            .map_err(|_| "the page did not answer in time".to_string())?
    })
    .await
    .map_err(crate::err)??;
    #[derive(serde::Deserialize)]
    struct Answer {
        ok: bool,
        v: serde_json::Value,
    }
    let a: Answer = serde_json::from_str(&out).map_err(crate::err)?;
    if a.ok {
        Ok(a.v.to_string())
    } else {
        Err(a.v.as_str().unwrap_or("script error").to_string())
    }
}

/// Go to URL in view ID and wait for the page to load.
#[tauri::command]
pub async fn web_navigate(
    app: AppHandle,
    loads: tauri::State<'_, SharedLoads>,
    id: String,
    url: String,
) -> Result<(), String> {
    let view = view(&app, &id)?;
    let label = crate::web_label(&id);
    let seen = loads.snapshot(&label).1;
    view.navigate(url.parse().map_err(crate::err)?).map_err(crate::err)?;
    let loads = loads.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        loads.settle(&label, seen, Duration::from_secs(5), Duration::from_secs(20))
    })
    .await
    .map_err(crate::err)
}

/// Wait until view ID has no load in flight, up to MS milliseconds. SINCE,
/// a load count a click answered, means a load after it must start first
/// (up to 5 s): the page said it is leaving.
#[tauri::command]
pub async fn web_settle(
    loads: tauri::State<'_, SharedLoads>,
    id: String,
    ms: u64,
    since: Option<u64>,
) -> Result<(), String> {
    let label = crate::web_label(&id);
    let (seen, start) = match since {
        Some(s) => (s, Duration::from_secs(5)),
        None => (loads.snapshot(&label).1, Duration::from_millis(0)),
    };
    let loads = loads.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        loads.settle(&label, seen, start, Duration::from_millis(ms))
    })
    .await
    .map_err(crate::err)
}

#[cfg(target_os = "macos")]
pub use native::own_scripts;

mod native {
    use objc2::rc::Retained;
    use objc2_app_kit::{NSEvent, NSEventModifierFlags, NSEventType, NSView, NSWindow};
    use objc2_foundation::{NSPoint, NSProcessInfo, NSString};

    /// Make SOURCE the view's only script. Tauri and wry add their own to
    /// every page (__TAURI_INTERNALS__, isTauri, the plugins'), unremovable
    /// from the page, and a page that looks for them knows it is no Safari.
    /// A view of compos's own pages needs them; a web page's view does not.
    pub unsafe fn own_scripts(wk: *mut std::ffi::c_void, source: &str) {
        use objc2::{MainThreadMarker, MainThreadOnly};
        use objc2_web_kit::{WKUserScript, WKUserScriptInjectionTime, WKWebView};
        let Some(mtm) = MainThreadMarker::new() else { return };
        let wv: &WKWebView = &*(wk as *const WKWebView);
        let ucc = wv.configuration().userContentController();
        ucc.removeAllUserScripts();
        let s = WKUserScript::initWithSource_injectionTime_forMainFrameOnly(
            WKUserScript::alloc(mtm),
            &NSString::from_str(source),
            WKUserScriptInjectionTime::AtDocumentStart,
            false,
        );
        ucc.addUserScript(&s);
    }

    pub unsafe fn parts(wk: *mut std::ffi::c_void) -> Result<(&'static NSView, Retained<NSWindow>), String> {
        let v: &NSView = &*(wk as *const NSView);
        let w = v.window().ok_or("the view has no window")?;
        Ok((v, w))
    }

    fn now() -> f64 {
        NSProcessInfo::processInfo().systemUptime()
    }

    pub fn flags(mods: &[String]) -> NSEventModifierFlags {
        let mut f = NSEventModifierFlags::empty();
        for m in mods {
            match m.as_str() {
                "shift" => f |= NSEventModifierFlags::Shift,
                "ctrl" | "control" => f |= NSEventModifierFlags::Control,
                "alt" | "option" => f |= NSEventModifierFlags::Option,
                "cmd" | "meta" | "command" => f |= NSEventModifierFlags::Command,
                _ => {}
            }
        }
        f
    }

    /// A left click at X Y, CSS pixels from the view's top left.
    pub unsafe fn click(wk: *mut std::ffi::c_void, x: f64, y: f64, count: isize, mods: NSEventModifierFlags) -> Result<(), String> {
        let (v, w) = parts(wk)?;
        let h = v.frame().size.height;
        let p = NSPoint::new(x, if v.isFlipped() { y } else { h - y });
        let at = v.convertPoint_toView(p, None);
        w.makeFirstResponder(Some(v));
        for (kind, n) in [(NSEventType::LeftMouseDown, count), (NSEventType::LeftMouseUp, count)] {
            let e = NSEvent::mouseEventWithType_location_modifierFlags_timestamp_windowNumber_context_eventNumber_clickCount_pressure(
                kind, at, mods, now(), w.windowNumber(), None, 0, n, 1.0,
            )
            .ok_or("no mouse event")?;
            match kind {
                NSEventType::LeftMouseDown => v.mouseDown(&e),
                _ => v.mouseUp(&e),
            }
        }
        Ok(())
    }

    /// The key CODE with CHARS, down and up.
    pub unsafe fn key(wk: *mut std::ffi::c_void, chars: &str, code: u16, mods: NSEventModifierFlags) -> Result<(), String> {
        let (v, w) = parts(wk)?;
        w.makeFirstResponder(Some(v));
        let s = NSString::from_str(chars);
        for kind in [NSEventType::KeyDown, NSEventType::KeyUp] {
            let e = NSEvent::keyEventWithType_location_modifierFlags_timestamp_windowNumber_context_characters_charactersIgnoringModifiers_isARepeat_keyCode(
                kind, NSPoint::new(0.0, 0.0), mods, now(), w.windowNumber(), None, &s, &s, false, code,
            )
            .ok_or("no key event")?;
            match kind {
                NSEventType::KeyDown => v.keyDown(&e),
                _ => v.keyUp(&e),
            }
        }
        Ok(())
    }

    /// Start BODY as async JavaScript in the page world; TX gets the string
    /// it returns, or the error.
    pub unsafe fn call_async(wk: *mut std::ffi::c_void, body: &str, tx: std::sync::mpsc::Sender<Result<String, String>>) {
        use objc2::runtime::AnyObject;
        use objc2_foundation::NSError;
        use objc2_web_kit::{WKContentWorld, WKWebView};
        let v: &WKWebView = &*(wk as *const WKWebView);
        let tx = std::sync::Mutex::new(Some(tx));
        let block = block2::RcBlock::new(move |res: *mut AnyObject, err: *mut NSError| {
            let out = if !err.is_null() {
                Err((*err).localizedDescription().to_string())
            } else if res.is_null() {
                Ok("null".to_string())
            } else {
                Ok((*(res as *const NSString)).to_string())
            };
            if let Some(tx) = tx.lock().unwrap().take() {
                let _ = tx.send(out);
            }
        });
        let world = WKContentWorld::pageWorld(objc2::MainThreadMarker::new_unchecked());
        v.callAsyncJavaScript_arguments_inFrame_inContentWorld_completionHandler(
            &NSString::from_str(body),
            None,
            None,
            &world,
            Some(&block),
        );
    }

    /// WebKit draws the view into an image, whatever covers it on screen;
    /// TX gets PATH once the PNG is written.
    pub unsafe fn snapshot(wk: *mut std::ffi::c_void, path: String, tx: std::sync::mpsc::Sender<Result<String, String>>) {
        use objc2_app_kit::{NSBitmapImageFileType, NSBitmapImageRep, NSImage};
        use objc2_foundation::{NSDictionary, NSError};
        use objc2_web_kit::WKWebView;
        let v: &WKWebView = &*(wk as *const WKWebView);
        let tx = std::sync::Mutex::new(Some(tx));
        let block = block2::RcBlock::new(move |img: *mut NSImage, err: *mut NSError| {
            let out = (|| -> Result<String, String> {
                if img.is_null() {
                    return Err(if err.is_null() {
                        "no image".to_string()
                    } else {
                        (*err).localizedDescription().to_string()
                    });
                }
                let tiff = (*img).TIFFRepresentation().ok_or("no image data")?;
                let rep = NSBitmapImageRep::imageRepWithData(&tiff).ok_or("no bitmap")?;
                let png = rep
                    .representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new())
                    .ok_or("no png")?;
                std::fs::write(&path, png.to_vec()).map_err(|e| e.to_string())?;
                Ok(path.clone())
            })();
            if let Some(tx) = tx.lock().unwrap().take() {
                let _ = tx.send(out);
            }
        });
        v.takeSnapshotWithConfiguration_completionHandler(None, &block);
    }

    /// The view's rect on screen, top-left origin, as screencapture -R wants.
    pub unsafe fn screen_rect(wk: *mut std::ffi::c_void) -> Result<(f64, f64, f64, f64), String> {
        let (v, w) = parts(wk)?;
        let r = w.convertRectToScreen(v.convertRect_toView(v.bounds(), None));
        let mtm = objc2::MainThreadMarker::new().ok_or("not the main thread")?;
        let screens = objc2_app_kit::NSScreen::screens(mtm);
        let top = screens.firstObject().ok_or("no screen")?.frame().size.height;
        Ok((r.origin.x, top - (r.origin.y + r.size.height), r.size.width, r.size.height))
    }
}

/// The macOS key code and characters for a named key.
fn named_key(name: &str) -> Option<(u16, String)> {
    let c = |u: u32| char::from_u32(u).unwrap().to_string();
    Some(match name {
        "Enter" | "Return" => (36, "\r".into()),
        "Tab" => (48, "\t".into()),
        "Escape" => (53, c(0x1b)),
        "Backspace" => (51, c(0x7f)),
        "Delete" => (117, c(0xF728)),
        "Space" => (49, " ".into()),
        "ArrowUp" | "Up" => (126, c(0xF700)),
        "ArrowDown" | "Down" => (125, c(0xF701)),
        "ArrowLeft" | "Left" => (123, c(0xF702)),
        "ArrowRight" | "Right" => (124, c(0xF703)),
        "Home" => (115, c(0xF729)),
        "End" => (119, c(0xF72B)),
        "PageUp" => (116, c(0xF72C)),
        "PageDown" => (121, c(0xF72D)),
        _ => return None,
    })
}

/// A native click at X Y (CSS pixels from the view's top left), then a wait
/// for any page load it started.
#[tauri::command]
pub async fn web_click(
    app: AppHandle,
    loads: tauri::State<'_, SharedLoads>,
    id: String,
    x: f64,
    y: f64,
    count: Option<isize>,
    mods: Option<Vec<String>>,
) -> Result<u64, String> {
    let view = view(&app, &id)?;
    let label = crate::web_label(&id);
    let seen = loads.snapshot(&label).1;
    let mods = mods.unwrap_or_default();
    let count = count.unwrap_or(1);
    #[cfg(target_os = "macos")]
    on_wk(&view, move |wk| unsafe { native::click(wk, x, y, count, native::flags(&mods)) }).await?;
    let loads = loads.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        loads.settle(&label, seen, Duration::from_millis(400), Duration::from_secs(20))
    })
    .await
    .map_err(crate::err)?;
    // the load count before the click: a later wait can ask for a load after it
    Ok(seen)
}

/// Native keys: TEXT typed one character at a time, or the named KEY
/// (Enter, Tab, Escape, Backspace, arrows, Home, End, PageUp, PageDown).
#[tauri::command]
pub async fn web_keys(
    app: AppHandle,
    loads: tauri::State<'_, SharedLoads>,
    id: String,
    text: Option<String>,
    key: Option<String>,
    mods: Option<Vec<String>>,
) -> Result<(), String> {
    let view = view(&app, &id)?;
    let label = crate::web_label(&id);
    let seen = loads.snapshot(&label).1;
    let mods = mods.unwrap_or_default();
    let mut strokes: Vec<(u16, String)> = Vec::new();
    if let Some(k) = key.as_deref() {
        match named_key(k) {
            Some(s) => strokes.push(s),
            None if k.chars().count() == 1 => strokes.push((0, k.to_string())),
            None => return Err(format!("unknown key {k}")),
        }
    }
    if let Some(t) = text {
        for ch in t.chars() {
            strokes.push(match ch {
                '\n' => (36, "\r".into()),
                '\t' => (48, "\t".into()),
                c => (0, c.to_string()),
            });
        }
    }
    #[cfg(target_os = "macos")]
    on_wk(&view, move |wk| unsafe {
        let f = native::flags(&mods);
        for (code, chars) in &strokes {
            native::key(wk, chars, *code, f)?;
        }
        Ok(())
    })
    .await?;
    let loads = loads.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        loads.settle(&label, seen, Duration::from_millis(200), Duration::from_secs(20))
    })
    .await
    .map_err(crate::err)
}

/// A PNG of view ID, drawn by WebKit, written to PATH.
#[tauri::command]
pub async fn web_snapshot(app: AppHandle, id: String, path: String) -> Result<String, String> {
    let view = view(&app, &id)?;
    let (tx, rx) = mpsc::channel::<Result<String, String>>();
    #[cfg(target_os = "macos")]
    view.with_webview(move |pw| unsafe { native::snapshot(pw.inner(), path, tx) })
        .map_err(crate::err)?;
    tauri::async_runtime::spawn_blocking(move || {
        rx.recv_timeout(Duration::from_secs(15))
            .map_err(|_| "no snapshot came".to_string())?
    })
    .await
    .map_err(crate::err)?
}
