//! Pinnace Host for Windows: the remote desktop server for the PC behind Pinnace. It speaks the same protocol as the
//! Mac host (`../Protocol/v1.md`) through the same Rust core, and runs from a console for now: open the pairing window,
//! list and remove devices, see who is connected.

#[cfg(not(windows))]
compile_error!("Pinnace Host for Windows builds only for Windows.");

mod advertise;
mod audio;
mod capture;
mod desk;
#[cfg(test)]
mod e2e;
mod encode;
mod hardware;
mod identity;
mod input;
mod launcher;
mod menus;
mod preview;
mod server;
mod session;
mod stream;
mod system;
mod trust;

use std::sync::Arc;
use std::time::{Duration, Instant};

use pinnace_ffi::Listener;
use tokio::io::{AsyncBufReadExt, BufReader};
use windows::Win32::UI::HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext};

use crate::server::Host;
use crate::trust::Trust;

const DEFAULT_PORT: u16 = 5988;

const HELP: &str = "\
Commands:
  p          open the pairing window for two minutes, to add a device
  c          close the pairing window
  d          list paired devices
  r <key>    remove the paired device whose key starts with <key>
  s          list connections
  q          quit";

struct Options {
    port: u16,
    pair: bool,
    data_dir: Option<std::path::PathBuf>,
    test_password: Option<String>,
}

/// The password a test run takes in place of the Windows account's (`--test-password`, in builds with the `probe`
/// feature only).
static TEST_PASSWORD: std::sync::OnceLock<String> = std::sync::OnceLock::new();

fn is_test_password(password: &str) -> bool {
    TEST_PASSWORD.get().is_some_and(|test| test == password)
}

fn options() -> anyhow::Result<Options> {
    let mut options = Options { port: DEFAULT_PORT, pair: false, data_dir: None, test_password: None };
    let mut arguments = std::env::args().skip(1);
    while let Some(argument) = arguments.next() {
        match argument.as_str() {
            "--port" => {
                options.port = arguments.next().ok_or_else(|| anyhow::anyhow!("--port needs a number"))?.parse()?;
            }
            "--pair" => options.pair = true,
            "--data-dir" => {
                options.data_dir = Some(arguments.next().ok_or_else(|| anyhow::anyhow!("--data-dir needs a folder"))?.into());
            }
            #[cfg(feature = "probe")]
            "--test-password" => {
                options.test_password =
                    Some(arguments.next().ok_or_else(|| anyhow::anyhow!("--test-password needs a password"))?);
            }
            "-h" | "--help" => {
                println!(
                    "pinnace-host [--port N] [--pair] [--data-dir DIR]\n\n  --port N         listen on port N, not {DEFAULT_PORT}\n  --pair           open the pairing window at once\n  --data-dir DIR   keep this PC's key and paired devices in DIR, not %APPDATA%\\Pinnace\n\n{HELP}"
                );
                std::process::exit(0);
            }
            other => anyhow::bail!("unknown argument {other}; see --help"),
        }
    }
    Ok(options)
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info,mdns_sd=warn")).init();
    let options = options()?;
    if options.test_password.is_some() && options.data_dir.is_none() {
        anyhow::bail!("--test-password needs --data-dir, so that a test never touches the real paired devices");
    }
    if let Some(dir) = options.data_dir.clone() {
        system::use_data_dir(dir);
    }
    // Places and sizes in physical pixels, on every monitor whatever its scaling.
    // SAFETY: called once, before any window or monitor query.
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }

    let identity = identity::load_or_create()?;
    let key = identity.key();
    let trust = match options.test_password.clone() {
        Some(password) => {
            let _ = TEST_PASSWORD.set(password);
            log::warn!("Test run: devices pair with the test password, not this PC's");
            Trust::load_checking(is_test_password)
        }
        None => Trust::load(),
    };
    let computer_name = system::computer_name();
    let host = Host::new(key.clone(), Arc::clone(&trust), computer_name.clone(), system::user_name());
    let listener = Listener::bind(identity, options.port)
        .await
        .map_err(|error| anyhow::anyhow!("can't listen on port {}: {error}", options.port))?;
    let port = listener.port();

    println!("Pinnace Host for Windows · {computer_name} · port {port}");
    println!("This PC's key: {key}");
    println!("{} paired device(s). Type h for help.", trust.approved().len());

    tokio::spawn({
        let host = Arc::clone(&host);
        async move {
            if let Err(error) = host.serve(listener).await {
                log::error!("Stopped listening: {error}");
            }
        }
    });
    tokio::spawn(advertise::run(Arc::clone(&trust), key, computer_name, port));
    tokio::spawn(show_pairing(Arc::clone(&trust)));
    if options.pair {
        trust.open_pairing_window();
    }

    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    let mut quit = false;
    while let Ok(Some(line)) = lines.next_line().await {
        let mut words = line.split_whitespace();
        match (words.next(), words.next()) {
            (Some("p"), _) => trust.open_pairing_window(),
            (Some("c"), _) => {
                trust.close_pairing_window();
                println!("Pairing window closed.");
            }
            (Some("d"), _) => {
                let approved = trust.approved();
                if approved.is_empty() {
                    println!("No paired devices. Type p to add one.");
                }
                for device in approved {
                    println!("  {} ({})  {}", device.name, trust::kind_name(device.kind), &device.key[..16]);
                }
            }
            (Some("r"), Some(prefix)) if prefix.len() >= 4 => {
                if trust.remove(prefix) {
                    println!("Removed. It has to pair again to connect.");
                } else {
                    println!("No paired device's key starts with {prefix}.");
                }
            }
            (Some("s"), _) => {
                let connected = host.connected();
                if connected.is_empty() {
                    println!("Nothing is connected.");
                }
                for connection in connected {
                    let who = connection.key.map_or("being let in".to_owned(), |key| format!("key {}", &key[..16]));
                    println!(
                        "  #{} from {}, {}, for {} s",
                        connection.id,
                        connection.source,
                        who,
                        connection.since.elapsed().as_secs()
                    );
                }
            }
            (Some("q"), _) => {
                quit = true;
                break;
            }
            (Some("h"), _) | (Some("?"), _) => println!("{HELP}"),
            (None, _) => {}
            _ => println!("Unknown command. Type h for help."),
        }
    }
    if !quit {
        // No console to read, as when started by a scheduled task: serve until the process is ended.
        std::future::pending::<()>().await;
    }
    trust.close_pairing_window();
    Ok(())
}

/// Shows the code to type while the pairing window is open, each time it changes, and closes the window when its time
/// is up.
async fn show_pairing(trust: Arc<Trust>) {
    let mut shown: Option<(String, Option<String>, bool)> = None;
    let mut ticks = tokio::time::interval(Duration::from_secs(1));
    loop {
        ticks.tick().await;
        trust.tick();
        let view = trust.window_view();
        let now = Instant::now();
        let current = view.as_ref().map(|view| (view.code.clone(), view.typing_client.clone(), view.code_passed));
        if current == shown {
            continue;
        }
        match &view {
            Some(view) if view.code_passed => println!("Code accepted. Waiting for the device to give this PC's password…"),
            Some(view) => {
                let left = view.window_end.saturating_duration_since(now).as_secs();
                let typing = view.typing_client.as_ref().map_or(String::new(), |name| format!(" — {name} is typing it"));
                println!(
                    "Pairing code: {} {}  (changes in {} s, window closes in {}:{:02}){typing}",
                    &view.code[..3],
                    &view.code[3..],
                    view.code_until.saturating_duration_since(now).as_secs(),
                    left / 60,
                    left % 60
                );
            }
            None if shown.is_some() => println!("Pairing window closed."),
            None => {}
        }
        shown = current;
    }
}
