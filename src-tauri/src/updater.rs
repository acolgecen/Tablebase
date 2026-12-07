//! Native, app-wide update flow for distributed macOS builds.

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use tauri::{AppHandle, Manager, Wry, async_runtime};
use tauri_plugin_dialog::{
    DialogExt, MessageDialogBuilder, MessageDialogButtons, MessageDialogKind,
};
use tauri_plugin_updater::UpdaterExt;

static UPDATE_IN_PROGRESS: AtomicBool = AtomicBool::new(false);

struct UpdateInProgress;

impl UpdateInProgress {
    fn start() -> Option<Self> {
        if UPDATE_IN_PROGRESS.swap(true, Ordering::AcqRel) {
            None
        } else {
            Some(Self)
        }
    }
}

impl Drop for UpdateInProgress {
    fn drop(&mut self) {
        UPDATE_IN_PROGRESS.store(false, Ordering::Release);
    }
}

fn has_update_feed(app: &AppHandle) -> bool {
    app.config().plugins.0.contains_key("updater")
}

pub fn initialize(app: &AppHandle) -> tauri::Result<()> {
    // The updater plugin requires a configured public key when it initializes.
    if has_update_feed(app) {
        app.plugin(tauri_plugin_updater::Builder::new().build())?;
    }
    Ok(())
}

pub fn check_for_updates(app: AppHandle) {
    let Some(operation) = UpdateInProgress::start() else {
        return;
    };

    // The release build embeds the endpoint and public key. Ordinary local
    // builds can run without release credentials or network access.
    if !has_update_feed(&app) {
        show_message(
            &app,
            operation,
            MessageDialogKind::Info,
            "Updates Unavailable",
            "This build does not have a signed update feed configured.",
        );
        return;
    }

    async_runtime::spawn(async move {
        let result = async {
            app.updater_builder()
                .timeout(Duration::from_secs(60))
                .build()?
                .check()
                .await
        }
        .await;

        match result {
            Ok(Some(update)) => {
                let message = format!(
                    "Tablebase {} is available. You’re running {}. Installing the update will restart Tablebase and close all open query tabs and results.",
                    update.version, update.current_version
                );
                let update_app = app.clone();
                update_dialog(&app, message)
                    .title("Tablebase Update Available")
                    .buttons(MessageDialogButtons::OkCancelCustom(
                        "Update and Restart".into(),
                        "Later".into(),
                    ))
                    .show(move |confirmed| {
                        if confirmed {
                            async_runtime::spawn(async move {
                                match update.download_and_install(|_, _| {}, || {}).await {
                                    Ok(()) => update_app.restart(),
                                    Err(error) => {
                                        eprintln!("could not install Tablebase update: {error}");
                                        show_message(
                                            &update_app,
                                            operation,
                                            MessageDialogKind::Error,
                                            "Update Failed",
                                            "Tablebase could not download, verify, or install the update. Check your connection and make sure Tablebase is in a writable location, then try again.",
                                        );
                                    }
                                }
                            });
                        }
                    });
            }
            Ok(None) => show_message(
                &app,
                operation,
                MessageDialogKind::Info,
                "You’re Up to Date",
                format!(
                    "Tablebase {} is the latest version available to this Mac.",
                    app.package_info().version
                ),
            ),
            Err(error) => {
                eprintln!("could not check for Tablebase updates: {error}");
                show_message(
                    &app,
                    operation,
                    MessageDialogKind::Error,
                    "Couldn’t Check for Updates",
                    "Tablebase could not reach a valid update feed. Try again later.",
                );
            }
        }
    });
}

fn show_message(
    app: &AppHandle,
    operation: UpdateInProgress,
    kind: MessageDialogKind,
    title: &str,
    message: impl Into<String>,
) {
    update_dialog(app, message)
        .title(title)
        .kind(kind)
        .show(move |_| drop(operation));
}

// Attach the prompt to a Tablebase window even if macOS has no key window
// while the menu action or network request is being handled.
fn update_dialog(app: &AppHandle, message: impl Into<String>) -> MessageDialogBuilder<Wry> {
    let dialog = app.dialog().message(message);
    let windows = app.webview_windows();
    let parent = windows
        .values()
        .find(|window| window.is_focused().unwrap_or(false))
        .or_else(|| windows.values().next());

    match parent {
        Some(window) => dialog.parent(window),
        None => dialog,
    }
}
