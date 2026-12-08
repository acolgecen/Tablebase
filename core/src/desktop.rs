use crate::application;
use crate::error::{AppError, AppResult};
use crate::file_open::PendingFiles;
use crate::model::ImportOptions;
use crate::state::AppState;
use minisign_verify::{PublicKey, Signature};
use serde::{Deserialize, Serialize};
use std::ffi::{CStr, CString, c_char};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

static DESKTOP: OnceLock<AppResult<AppState>> = OnceLock::new();
static PENDING: OnceLock<PendingFiles> = OnceLock::new();

#[derive(Deserialize)]
#[serde(
    tag = "command",
    content = "args",
    rename_all = "snake_case",
    rename_all_fields = "camelCase"
)]
enum Command {
    NewWindow,
    CloseWindow,
    QueueFiles {
        paths: Vec<PathBuf>,
    },
    TakePendingFiles,
    AddFiles {
        paths: Vec<PathBuf>,
    },
    CloseFile {
        path: PathBuf,
    },
    ConfigureFile {
        path: PathBuf,
        options: ImportOptions,
        abbreviation: String,
    },
    EnvInfo,
    StartQuery {
        sql: String,
        page_size: Option<u64>,
    },
    FetchPage {
        query_id: u64,
        page: u64,
        page_size: Option<u64>,
    },
    CountQuery {
        query_id: u64,
    },
    CancelQuery {
        query_id: u64,
    },
    ExportResults {
        query_id: u64,
        destination: PathBuf,
    },
}

fn json<T: Serialize>(result: AppResult<T>) -> String {
    serde_json::to_string(&result).unwrap_or_else(|_| {
        r#"{"Err":{"kind":"Internal","message":"Could not encode the desktop response."}}"#.into()
    })
}

fn dispatch(state: &AppState, pending: &PendingFiles, window: &str, command: Command) -> String {
    let page_size = |size: Option<u64>| {
        size.unwrap_or(state.config.default_page_size)
            .clamp(1, 100_000)
    };
    match command {
        Command::NewWindow => json(state.new_window()),
        Command::CloseWindow => {
            pending.remove(window);
            state.remove_env(window);
            json(Ok(()))
        }
        Command::QueueFiles { paths } => json(pending.push(window, paths)),
        Command::TakePendingFiles => json(pending.take(window)),
        Command::AddFiles { paths } => json(application::add_paths(state, window, paths)),
        Command::CloseFile { path } => json(application::close_path(state, window, &path)),
        Command::ConfigureFile {
            path,
            options,
            abbreviation,
        } => json(application::configure_path(
            state,
            window,
            &path,
            &options,
            &abbreviation,
        )),
        Command::EnvInfo => json(application::environment_info(state, window)),
        Command::StartQuery {
            sql,
            page_size: size,
        } => json(application::start_query(
            state,
            window,
            &sql,
            page_size(size),
        )),
        Command::FetchPage {
            query_id,
            page,
            page_size: size,
        } => json(application::fetch_page(
            state,
            window,
            query_id,
            page,
            page_size(size),
        )),
        Command::CountQuery { query_id } => json(application::count_query(state, window, query_id)),
        Command::CancelQuery { query_id } => {
            application::cancel_query(state, window, query_id);
            json(Ok(()))
        }
        Command::ExportResults {
            query_id,
            destination,
        } => json(application::export_query(
            state,
            window,
            query_id,
            &destination,
        )),
    }
}

fn internal(error: impl std::fmt::Display) -> AppError {
    AppError::Internal(error.to_string())
}

fn output(callback: impl FnOnce() -> AppResult<String> + std::panic::UnwindSafe) -> *mut c_char {
    let result = std::panic::catch_unwind(callback)
        .unwrap_or_else(|_| Err(internal("Unexpected error in the Rust backend.")));
    let encoded = result.unwrap_or_else(|error| json::<()>(Err(error)));
    CString::new(encoded).expect("JSON escapes NUL").into_raw()
}

// SAFETY: Swift supplies valid NUL-terminated inputs for the duration of each call.
unsafe fn input<'a>(raw: *const c_char) -> AppResult<&'a str> {
    if raw.is_null() {
        return Err(internal("Missing desktop bridge argument."));
    }
    unsafe { CStr::from_ptr(raw) }.to_str().map_err(internal)
}

#[unsafe(no_mangle)]
extern "C" fn tablebase_call(window: *const c_char, request: *const c_char) -> *mut c_char {
    output(|| {
        // The pointers are borrowed for this call and never retained.
        let (window, request) = unsafe { (input(window)?, input(request)?) };
        let command = serde_json::from_str(request).map_err(internal)?;
        let state = DESKTOP
            .get_or_init(AppState::new)
            .as_ref()
            .map_err(Clone::clone)?;
        Ok(dispatch(
            state,
            PENDING.get_or_init(PendingFiles::default),
            window,
            command,
        ))
    })
}

#[unsafe(no_mangle)]
extern "C" fn tablebase_free(response: *mut c_char) {
    if !response.is_null() {
        // Only pointers returned by this bridge may be passed here, exactly once.
        drop(unsafe { CString::from_raw(response) });
    }
}

#[unsafe(no_mangle)]
extern "C" fn tablebase_verify_update(
    path: *const c_char,
    public_key: *const c_char,
    signature: *const c_char,
    version: *const c_char,
) -> *mut c_char {
    output(|| {
        // Swift decodes the feed's outer base64 encoding before passing the strings here.
        let (path, key, signature, version) = unsafe {
            (
                input(path)?,
                input(public_key)?,
                input(signature)?,
                input(version)?,
            )
        };
        verify_update(Path::new(path), key, signature, version)?;
        Ok(json(Ok(())))
    })
}

fn verify_update(path: &Path, key: &str, signature: &str, version: &str) -> AppResult<()> {
    let key = PublicKey::decode(key).map_err(internal)?;
    let signature = Signature::decode(signature).map_err(internal)?;
    let mut verifier = key.verify_stream(&signature).map_err(internal)?;
    let mut archive = BufReader::new(std::fs::File::open(path)?);
    loop {
        let bytes = archive.fill_buf()?;
        if bytes.is_empty() {
            break;
        }
        verifier.update(bytes);
        let length = bytes.len();
        archive.consume(length);
    }
    verifier.finalize().map_err(internal)?;
    let mut signed_versions = signature
        .trusted_comment()
        .split('\t')
        .filter_map(|field| field.strip_prefix("version:"));
    if signed_versions
        .next()
        .is_some_and(|signed| signed != version)
        || signed_versions.next().is_some()
    {
        return Err(internal(
            "The signed archive version does not match the update feed.",
        ));
    }
    // Older Tauri signers do not include a version comment. The installer
    // also requires the authenticated bundle's Info.plist version to match.
    Ok(())
}
