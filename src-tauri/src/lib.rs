use std::io::{BufRead, BufReader};
use std::net::{SocketAddr, TcpStream};
#[cfg(unix)]
use std::os::unix::process::CommandExt;
#[cfg(windows)]
use std::os::windows::process::CommandExt;
use std::process::{Command as StdCommand, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;
#[cfg(unix)]
use std::time::Instant;

use tauri::menu::{MenuBuilder, MenuItemBuilder, PredefinedMenuItem, SubmenuBuilder};
use tauri::{Emitter, Manager, RunEvent};
use tauri_plugin_updater::UpdaterExt;

#[cfg(windows)]
const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;

// Shutdown: TERM the backend's group first so the BEAM halts through
// its normal shutdown (Sidecar.terminate stops the engine it spawned),
// and hard-kill only what survives the grace period. The engine is its
// own process group and may predate this run, so a sweep over the
// sidecar pidfile finishes the job however the backend died.
#[cfg(unix)]
fn kill_backend(pid: i32) {
    unsafe {
        libc::kill(-pid, libc::SIGTERM);
    }
    if !wait_group_gone(pid, 5_000) {
        unsafe {
            libc::kill(-pid, libc::SIGKILL);
        }
    }
    sweep_sidecar_engine();
}

#[cfg(unix)]
fn wait_group_gone(pgid: i32, timeout_ms: u64) -> bool {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);

    loop {
        if unsafe { libc::kill(-pgid, 0) } != 0 {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[cfg(windows)]
fn kill_backend(pid: i32) {
    taskkill(&["/PID", &pid.to_string(), "/T", "/F"]);
    sweep_sidecar_engine();
}

#[cfg(windows)]
fn taskkill(args: &[&str]) {
    let _ = StdCommand::new("taskkill")
        .args(args)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

// <home>/sidecar.json — the sidecar's record of the engine it owns.
// HIGHWIRE_HOME mirrors config/runtime.exs; anything unreadable just
// skips the sweep.
fn sidecar_pidfile() -> Option<std::path::PathBuf> {
    let raw = std::env::var("HIGHWIRE_HOME").unwrap_or_else(|_| "~/.highwire".to_string());

    let home = match raw.strip_prefix("~/") {
        Some(rest) => std::path::PathBuf::from(std::env::var("HOME").ok()?).join(rest),
        None => std::path::PathBuf::from(raw),
    };

    Some(home.join("sidecar.json"))
}

fn sidecar_engine_pid(path: &std::path::Path) -> Option<i32> {
    let body = std::fs::read_to_string(path).ok()?;
    let json: serde_json::Value = serde_json::from_str(&body).ok()?;
    json.get("os_pid")?.as_i64().map(|pid| pid as i32)
}

// The pidfile can outlive its engine (and pids get reused) — only a
// process that still looks like the Erlang VM gets a signal. Mirrors
// the sidecar's beam?/1 check.
#[cfg(unix)]
fn looks_like_engine(pid: i32) -> bool {
    match StdCommand::new("ps")
        .args(["-p", &pid.to_string(), "-o", "comm="])
        .output()
    {
        Ok(out) if out.status.success() => {
            let comm = String::from_utf8_lossy(&out.stdout);
            comm.contains("beam") || comm.contains("/erl")
        }
        _ => false,
    }
}

#[cfg(windows)]
fn looks_like_engine(pid: i32) -> bool {
    match StdCommand::new("tasklist")
        .args(["/FO", "CSV", "/NH", "/FI", &format!("PID eq {pid}")])
        .output()
    {
        Ok(out) => {
            let text = String::from_utf8_lossy(&out.stdout).to_lowercase();
            text.contains("beam") || text.contains("erl")
        }
        Err(_) => false,
    }
}

// A graceful backend shutdown removes the pidfile itself; what is left
// here is either a backend that died abruptly or an engine from an
// earlier run — TERM, give it the same grace, then KILL what is left.
#[cfg(unix)]
fn sweep_sidecar_engine() {
    let Some(path) = sidecar_pidfile() else {
        return;
    };
    let Some(pid) = sidecar_engine_pid(&path) else {
        return;
    };

    if !looks_like_engine(pid) {
        return;
    }

    unsafe {
        libc::kill(pid, libc::SIGTERM);
    }

    let deadline = Instant::now() + Duration::from_millis(5_000);

    loop {
        if unsafe { libc::kill(pid, 0) } != 0 {
            break;
        }
        if Instant::now() >= deadline {
            unsafe {
                libc::kill(pid, libc::SIGKILL);
            }
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }

    let _ = std::fs::remove_file(&path);
}

#[cfg(windows)]
fn sweep_sidecar_engine() {
    let Some(path) = sidecar_pidfile() else {
        return;
    };
    let Some(pid) = sidecar_engine_pid(&path) else {
        return;
    };

    if looks_like_engine(pid) {
        taskkill(&["/PID", &pid.to_string(), "/T", "/F"]);
        let _ = std::fs::remove_file(&path);
    }
}

// The Elixir (Burrito) backend serves the LiveView on this port.
const BACKEND_URL: &str = "http://localhost:24042";
const BACKEND_ADDR: &str = "127.0.0.1:24042";

// The dashboard is its own document with its own scripts, so the page that
// listens for the navigate event is not there. A page under this path takes
// its target as a full load instead.
fn on_dashboard(url: &tauri::Url) -> bool {
    let path = url.path();
    path == "/dashboard" || path.starts_with("/dashboard/")
}

fn build_menu(app: &tauri::App) -> tauri::Result<()> {
    let handle = app.handle();

    let timeline = MenuItemBuilder::with_id("timeline", "Timeline")
        .accelerator("CmdOrCtrl+1")
        .build(handle)?;
    let network = MenuItemBuilder::with_id("network", "Network")
        .accelerator("CmdOrCtrl+2")
        .build(handle)?;
    let dashboard = MenuItemBuilder::with_id("dashboard", "Dashboard")
        .accelerator("CmdOrCtrl+D")
        .build(handle)?;
    let prefs = MenuItemBuilder::with_id("prefs", "Preferences")
        .accelerator("CmdOrCtrl+,")
        .build(handle)?;
    let profile = MenuItemBuilder::with_id("profile", "My Profile")
        .accelerator("CmdOrCtrl+Shift+P")
        .build(handle)?;
    let reload = MenuItemBuilder::with_id("reload", "Reload")
        .accelerator("CmdOrCtrl+R")
        .build(handle)?;
    let close_window = PredefinedMenuItem::close_window(handle, None)?;
    let about = PredefinedMenuItem::about(
        handle,
        Some("About HighWire"),
        Some(tauri::menu::AboutMetadata {
            license: Some("MIT".into()),
            ..Default::default()
        }),
    )?;
    let quit = PredefinedMenuItem::quit(handle, Some("Quit HighWire"))?;
    // Nothing checks for updates on its own: this item is the only way in.
    let check_updates =
        MenuItemBuilder::with_id("check-updates", "Check for Updates…").build(handle)?;

    let undo = PredefinedMenuItem::undo(handle, None)?;
    let redo = PredefinedMenuItem::redo(handle, None)?;
    let cut = PredefinedMenuItem::cut(handle, None)?;
    let copy = PredefinedMenuItem::copy(handle, None)?;
    let paste = PredefinedMenuItem::paste(handle, None)?;
    let select_all = PredefinedMenuItem::select_all(handle, None)?;
    // macOS opens the Character Viewer from a menu item holding this key
    // equivalent, so the shortcut only works while an item claims it.
    #[cfg(target_os = "macos")]
    let emoji = MenuItemBuilder::with_id("emoji", "Emoji & Symbols")
        .accelerator("Ctrl+Cmd+Space")
        .build(handle)?;

    let edit = SubmenuBuilder::new(handle, "Edit")
        .item(&undo)
        .item(&redo)
        .separator()
        .item(&cut)
        .item(&copy)
        .item(&paste)
        .separator()
        .item(&select_all);
    #[cfg(target_os = "macos")]
    let edit = edit.separator().item(&emoji);
    let edit = edit.build()?;

    let highwire = SubmenuBuilder::new(handle, "HighWire")
        .item(&about)
        .item(&check_updates)
        .separator()
        .item(&prefs)
        .separator()
        .item(&quit)
        .build()?;
    let go_settings = MenuItemBuilder::with_id("prefs", "Settings").build(handle)?;
    let go = SubmenuBuilder::new(handle, "Go")
        .item(&timeline)
        .item(&profile)
        .item(&network)
        .item(&go_settings)
        .separator()
        .item(&dashboard)
        .build()?;
    let view = SubmenuBuilder::new(handle, "View").item(&reload).build()?;
    let window = SubmenuBuilder::new(handle, "Window")
        .item(&close_window)
        .build()?;

    let menu = MenuBuilder::new(handle)
        .item(&highwire)
        .item(&go)
        .item(&edit)
        .item(&view)
        .item(&window)
        .build()?;

    app.set_menu(menu)?;
    Ok(())
}

// Opens the macOS Character Viewer at the current insertion point. The
// responder chain ends at NSApplication, which is what the standard Edit >
// Emoji & Symbols item invokes, so calling it directly is equivalent to the
// menu action firing.
#[cfg(target_os = "macos")]
fn show_character_palette() {
    use objc2::MainThreadMarker;
    use objc2_app_kit::NSApplication;

    let Some(mtm) = MainThreadMarker::new() else {
        return;
    };
    NSApplication::sharedApplication(mtm).orderFrontCharacterPalette(None);
}

// Spawns the backend synchronously and returns its PID once recorded, so
// there is never a window where a quit would miss the PID and orphan the
// backend. Output pumping and reaping continue on background threads.
fn start_backend() -> Option<i32> {
    let mut exe = match std::env::current_exe() {
        Ok(exe) => exe,
        Err(err) => {
            eprintln!("[highwire] unable to resolve the app executable: {err}");
            return None;
        }
    };
    exe.set_file_name("highwire-backend");

    let mut command = StdCommand::new(exe);
    #[cfg(unix)]
    command
        .arg("--no-halt")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0);
    #[cfg(windows)]
    command
        .arg("--no-halt")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .creation_flags(CREATE_NEW_PROCESS_GROUP);

    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(err) => {
            eprintln!("[highwire] failed to spawn the backend: {err}");
            return None;
        }
    };

    let stdout = child.stdout.take().map(BufReader::new);
    let stderr = child.stderr.take().map(BufReader::new);
    let pid = child.id() as i32;

    if let Some(stdout) = stdout {
        std::thread::spawn(move || {
            for line in stdout.lines().map_while(Result::ok) {
                println!("[highwire] {}", line.trim_end());
            }
        });
    }
    if let Some(stderr) = stderr {
        std::thread::spawn(move || {
            for line in stderr.lines().map_while(Result::ok) {
                eprintln!("[highwire] {}", line.trim_end());
            }
        });
    }

    // Reap the child so it doesn't linger as a zombie after it exits.
    std::thread::spawn(move || {
        let _ = child.wait();
    });

    println!("[highwire] backend started");
    Some(pid)
}

fn wait_for_backend() {
    let addr: SocketAddr = BACKEND_ADDR.parse().expect("valid socket address");
    let mut attempts = 0;
    while attempts < 150 {
        if TcpStream::connect_timeout(&addr, Duration::from_millis(200)).is_ok() {
            return;
        }
        std::thread::sleep(Duration::from_millis(200));
        attempts += 1;
    }
    eprintln!("[highwire] backend did not come up in time");
}

// The config-defined window can't grant new windows (a builder-only
// hook would be needed), so target="_blank" links from the page used
// to be dropped on the floor. The page hands external URLs here
// instead: one allowlist gate, then the platform's own "open this"
// launcher takes it to the system browser.
fn acceptable_external(url: &str) -> Result<tauri::Url, String> {
    let parsed = tauri::Url::parse(url).map_err(|err| err.to_string())?;

    match parsed.scheme() {
        "http" | "https" | "mailto" => Ok(parsed),
        scheme => Err(format!("refusing to open {scheme} URLs")),
    }
}

#[tauri::command]
fn open_external(url: String) -> Result<(), String> {
    acceptable_external(&url)?;

    #[cfg(target_os = "macos")]
    let mut command = {
        let mut command = StdCommand::new("open");
        command.arg(&url);
        command
    };
    #[cfg(windows)]
    let mut command = {
        let mut command = StdCommand::new("cmd");
        command.args(["/C", "start", ""]);
        command.arg(&url);
        command
    };
    #[cfg(not(any(target_os = "macos", windows)))]
    let mut command = {
        let mut command = StdCommand::new("xdg-open");
        command.arg(&url);
        command
    };

    let mut child = command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|err| err.to_string())?;

    // Reap the launcher so repeated link clicks never accumulate
    // zombies; it exits as soon as the browser accepts the URL.
    std::thread::spawn(move || {
        let _ = child.wait();
    });

    Ok(())
}

// The updater reads the signed manifest the release workflow publishes
// beside the installers, so an install moves itself forward instead of
// waiting for someone to find the GitHub page. Only the reader's menu
// action calls this; the client never reaches the network on its own.
// A check that finds nothing is the ordinary case and answers None.
#[tauri::command]
async fn check_update(app: tauri::AppHandle) -> Result<Option<String>, String> {
    let updater = app.updater().map_err(|err| err.to_string())?;
    let update = updater.check().await.map_err(|err| err.to_string())?;

    Ok(update.map(|update| update.version.clone()))
}

// Downloads and installs whatever `check_update` last offered, verifying
// it against the signing key in the config, then relaunches into the new
// build so the backend restarts with it. A large app bundle takes a
// while, so each percent lands in the banner as it arrives (one event
// per percent, not per chunk).
#[tauri::command]
async fn install_update(app: tauri::AppHandle) -> Result<(), String> {
    let updater = app.updater().map_err(|err| err.to_string())?;

    let Some(update) = updater.check().await.map_err(|err| err.to_string())? else {
        return Err("the release is no longer offered".into());
    };

    let handle = app.clone();
    let mut last_percent = None;

    update
        .download_and_install(
            move |downloaded, total| {
                let Some(total) = total.filter(|total| *total > 0) else {
                    return;
                };

                let percent = (downloaded as u64 * 100 / total) as u8;

                if Some(percent) != last_percent {
                    last_percent = Some(percent);
                    let _ = handle.emit("updates://progress", percent);
                }
            },
            || {},
        )
        .await
        .map_err(|err| err.to_string())?;

    #[cfg(target_os = "macos")]
    {
        relaunch_with_the_pin(&app);
        Ok(())
    }

    #[cfg(not(target_os = "macos"))]
    {
        app.restart();
    }
}

// tauri 2.12.2 through 2.12.5 launch the new copy with `open -n` while this
// instance is still alive, so the Dock adds a second, unpinned tile and the
// pinned one looks closed until a manual restart. A detached shell waits for
// this process to go, then opens the bundle now on disk, so LaunchServices
// sees one app before and after. The wait outlasts backend shutdown (two
// five-second graces) and still gives up on a hung exit.
#[cfg(target_os = "macos")]
fn relaunch_with_the_pin(app: &tauri::AppHandle) {
    let exe = std::env::current_exe().ok();

    let Some(bundle) = exe.as_deref().and_then(macos_bundle) else {
        app.restart();
    };

    // Both values arrive as arguments, so no path is spliced into the script.
    let script = "i=0; \
        while kill -0 \"$1\" 2>/dev/null && [ \"$i\" -lt 300 ]; do sleep 0.1; i=$((i+1)); done; \
        open -n \"$2\"";

    let _ = StdCommand::new("/bin/sh")
        .args(["-c", script, "highwire-relaunch"])
        .arg(std::process::id().to_string())
        .arg(&bundle)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn();

    app.exit(0);
}

#[cfg(target_os = "macos")]
fn macos_bundle(exe: &std::path::Path) -> Option<std::path::PathBuf> {
    exe.ancestors()
        .find(|path| path.extension().is_some_and(|ext| ext == "app"))
        .map(std::path::Path::to_path_buf)
}

// WKWebView reads "Check Spelling While Typing" from the app's user
// defaults when it creates its editor, and a fresh install has the key
// absent, which reads as off: no misspelled word is ever underlined,
// whatever the page's spellcheck attribute says. Seed it once, before any
// window exists (a setup hook is too late, the webview is already built),
// and leave an existing value alone so turning it off sticks. Windows and
// Linux need no equivalent: WebView2 uses the OS checker, WebKitGTK ships
// enabled with the locale's Enchant dictionary.
#[cfg(target_os = "macos")]
fn configure_spellcheck() {
    use objc2_foundation::{NSString, NSUserDefaults};

    let defaults = NSUserDefaults::standardUserDefaults();
    let key = NSString::from_str("WebContinuousSpellCheckingEnabled");
    if defaults.objectForKey(&key).is_none() {
        defaults.setBool_forKey(true, &key);
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    #[cfg(target_os = "macos")]
    configure_spellcheck();

    let backend_pid: Arc<Mutex<Option<i32>>> = Arc::new(Mutex::new(None));
    let exit_pid = backend_pid.clone();
    tauri::Builder::default()
        .plugin(tauri_plugin_window_state::Builder::default().build())
        .plugin(tauri_plugin_updater::Builder::new().build())
        .invoke_handler(tauri::generate_handler![
            open_external,
            check_update,
            install_update
        ])
        .setup(move |app| {
            build_menu(app)?;
            // Spawn synchronously so the PID is recorded before any event
            // (including a fast quit) can be processed.
            *backend_pid.lock().unwrap() = start_backend();

            let handle = app.handle().clone();
            std::thread::spawn(move || {
                wait_for_backend();
                if let Some(window) = handle.get_webview_window("main") {
                    let _ = window.navigate(BACKEND_URL.parse().expect("valid backend URL"));
                }
            });

            Ok(())
        })
        .on_menu_event(|app, event| {
            let window = app.get_webview_window("main");

            let load = |path: &str| {
                if let Some(window) = &window {
                    let _ = window.eval(&format!("window.location.href = \"{}\"", path));
                }
            };

            // Menu navigation asks the page to move rather than loading it
            // again: the webview hands the path to LiveView, which swaps the
            // page in place, so the rail, the history and anything the page
            // holds beside it survive the trip. Dashboard keeps a full load
            // because it belongs to its own live session, and a page on the
            // dashboard has no listener for the hand-over, so it loads the
            // target the same way.
            let navigate = |path: &str| {
                let on_dashboard = window
                    .as_ref()
                    .and_then(|window| window.url().ok())
                    .is_some_and(|url| on_dashboard(&url));

                if on_dashboard {
                    load(path);
                } else {
                    let _ = app.emit("app://navigate", path);
                }
            };

            match event.id().as_ref() {
                "timeline" => navigate("/"),
                "network" => navigate("/network"),
                "dashboard" => load("/dashboard"),
                "prefs" => navigate("/settings"),
                "profile" => navigate("/profile"),
                "reload" => {
                    if let Some(window) = &window {
                        let _ = window.reload();
                    }
                }
                "check-updates" => {
                    // The webview owns the card and the download; the menu
                    // only says the reader asked.
                    let _ = app.emit("updates://check", ());
                }
                #[cfg(target_os = "macos")]
                "emoji" => show_character_palette(),
                _ => {}
            }
        })
        .on_window_event(|window, event| {
            // Closing the app window quits the app (and thus kills the
            // backend) even on macOS, where the default is to keep the
            // process alive without windows.
            if let tauri::WindowEvent::Destroyed = event {
                window.app_handle().exit(0);
            }
        })
        .build(tauri::generate_context!())
        .expect("error while building tauri application")
        .run(move |_app, event| {
            if let RunEvent::Exit = event {
                if let Some(pid) = exit_pid.lock().unwrap().take() {
                    kill_backend(pid);
                    println!("[highwire] backend killed");
                }
            }
        });
}

#[cfg(test)]
mod tests {
    use super::acceptable_external;

    #[test]
    fn allows_the_link_schemes_a_feed_can_carry() {
        assert!(acceptable_external("https://example.com/a?b=1").is_ok());
        assert!(acceptable_external("http://example.com").is_ok());
        assert!(acceptable_external("mailto:someone@example.com").is_ok());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_bundle_is_the_app_around_the_binary() {
        let exe = std::path::Path::new("/Applications/HighWire.app/Contents/MacOS/highwire");

        assert_eq!(
            super::macos_bundle(exe).unwrap(),
            std::path::Path::new("/Applications/HighWire.app")
        );
        assert_eq!(
            super::macos_bundle(std::path::Path::new("/tmp/highwire")),
            None
        );
    }

    #[test]
    fn recognizes_dashboard_pages() {
        let url = |s: &str| s.parse::<tauri::Url>().unwrap();

        assert!(super::on_dashboard(&url("http://localhost:24042/dashboard")));
        assert!(super::on_dashboard(&url(
            "http://localhost:24042/dashboard/highwire"
        )));
        assert!(!super::on_dashboard(&url("http://localhost:24042/")));
        assert!(!super::on_dashboard(&url("http://localhost:24042/dashboards")));
    }

    #[test]
    fn refuses_anything_that_isnt_a_web_or_mail_link() {
        assert!(acceptable_external("file:///etc/passwd").is_err());
        assert!(acceptable_external("javascript:alert(1)").is_err());
        assert!(acceptable_external("data:text/html,<b>x</b>").is_err());
        assert!(acceptable_external("tauri://localhost").is_err());
        assert!(acceptable_external("not a url").is_err());
    }
}
