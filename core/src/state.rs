//! Application state shared across desktop command invocations.
//!
//! State is **per window**: every window (keyed by its native window label) owns an
//! independent [`Environment`]. Windows never share mutable data, so opening,
//! querying, or closing files in one window can never affect another.

use crate::cache::CacheStore;
use crate::environment::{Environment, QueryPlan};
use crate::error::{AppError, AppResult};
use crate::guardrail::ValidatedQuery;
use crate::query_session::{QueryManager, QuerySession};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

/// Tunable defaults for the app.
#[derive(Debug, Clone, Copy)]
pub struct AppConfig {
    /// Default rows per page (the product spec's "top 2000 rows").
    pub default_page_size: u64,
    /// Upper bound on the on-disk cache before LRU eviction kicks in.
    pub cache_cap_bytes: u64,
}

impl Default for AppConfig {
    fn default() -> Self {
        Self {
            default_page_size: 2000,
            cache_cap_bytes: 8 * 1024 * 1024 * 1024, // 8 GiB
        }
    }
}

/// One instance for the whole app.
///
/// Each window's [`Environment`] sits behind its own short-lived metadata lock;
/// query jobs capture immutable plans and release it before opening DuckDB.
/// The outer lock is held only long enough to look up or create the window Arc.
pub struct AppState {
    envs: Mutex<HashMap<String, Arc<Mutex<Environment>>>>,
    /// Source of unique labels for windows opened at runtime.
    next_window_id: AtomicU64,
    pub config: AppConfig,
    cache: CacheStore,
    pub sessions: QueryManager,
}

impl AppState {
    pub fn new() -> AppResult<Self> {
        let config = AppConfig::default();
        let cache = CacheStore::production(config.cache_cap_bytes)?;
        Ok(Self::with_cache(cache, config))
    }

    pub(crate) fn with_cache(cache: CacheStore, config: AppConfig) -> Self {
        Self {
            envs: Mutex::new(HashMap::new()),
            next_window_id: AtomicU64::new(1),
            config,
            cache,
            sessions: QueryManager::new(),
        }
    }

    pub fn env(&self, label: &str) -> AppResult<Arc<Mutex<Environment>>> {
        self.envs
            .lock()
            .map_err(|_| AppError::lock_poisoned())?
            .get(label)
            .cloned()
            .ok_or_else(window_closed)
    }

    pub fn create_session(
        &self,
        label: &str,
        plan: QueryPlan,
        query: ValidatedQuery,
    ) -> AppResult<Arc<QuerySession>> {
        let envs = self.envs.lock().map_err(|_| AppError::lock_poisoned())?;
        if !envs.contains_key(label) {
            return Err(window_closed());
        }
        self.sessions.create(label, plan, query)
    }

    pub fn remove_env(&self, label: &str) {
        if let Ok(mut envs) = self.envs.lock() {
            envs.remove(label);
            self.sessions.remove_window(label);
        }
    }

    pub fn new_window(&self) -> AppResult<String> {
        let label = format!(
            "win-{}",
            self.next_window_id.fetch_add(1, Ordering::Relaxed)
        );
        self.envs
            .lock()
            .map_err(|_| AppError::lock_poisoned())?
            .insert(
                label.clone(),
                Arc::new(Mutex::new(Environment::new(self.cache.clone()))),
            );
        Ok(label)
    }
}

fn window_closed() -> AppError {
    AppError::QuerySession("This Tablebase window has closed.".into())
}
