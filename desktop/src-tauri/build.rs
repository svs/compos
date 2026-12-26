// The native web view's commands, named so a capability can grant them
// to the editor page, which the daemon serves from a remote origin.
const COMMANDS: &[&str] = &["web_show", "web_hide", "web_close", "web_reset", "web_go", "web_set_cookies",
    "web_eval", "web_popups", "web_eval_async", "web_navigate", "web_settle", "web_click", "web_keys", "web_snapshot",
    "menu_set", "window_open", "daemon_switch"];

fn main() {
    tauri_build::try_build(
        tauri_build::Attributes::new()
            .app_manifest(tauri_build::AppManifest::new().commands(COMMANDS)),
    )
    .expect("failed to run tauri-build");
}
