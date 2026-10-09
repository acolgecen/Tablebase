//! Native file deliveries wait here until the receiving frontend is ready.

use crate::error::{AppError, AppResult};
use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::Mutex;

#[derive(Default)]
pub struct PendingFiles(Mutex<HashMap<String, VecDeque<Vec<PathBuf>>>>);

impl PendingFiles {
    pub fn push(&self, window: &str, paths: Vec<PathBuf>) -> AppResult<()> {
        if !paths.is_empty() {
            self.0
                .lock()
                .map_err(|_| AppError::lock_poisoned())?
                .entry(window.into())
                .or_default()
                .push_back(paths);
        }
        Ok(())
    }

    pub fn take(&self, window: &str) -> AppResult<Option<Vec<PathBuf>>> {
        let mut pending = self.0.lock().map_err(|_| AppError::lock_poisoned())?;
        let paths = pending.get_mut(window).and_then(VecDeque::pop_front);
        if pending.get(window).is_some_and(VecDeque::is_empty) {
            pending.remove(window);
        }
        Ok(paths)
    }

    pub fn remove(&self, window: &str) {
        if let Ok(mut pending) = self.0.lock() {
            pending.remove(window);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deliveries_survive_startup_and_stay_in_their_receiving_window() {
        let pending = PendingFiles::default();
        let first = vec![PathBuf::from("/tmp/first file.csv")];
        let second = vec![PathBuf::from("/tmp/second.csv")];
        pending.push("win-1", first.clone()).unwrap();
        pending.push("win-2", second.clone()).unwrap();
        pending.push("win-1", second.clone()).unwrap();
        assert_eq!(pending.take("win-1").unwrap(), Some(first));
        assert_eq!(pending.take("win-1").unwrap(), Some(second.clone()));
        assert_eq!(pending.take("win-1").unwrap(), None);
        assert_eq!(pending.take("win-2").unwrap(), Some(second));
    }

    #[test]
    fn closing_a_window_discards_only_its_pending_deliveries() {
        let pending = PendingFiles::default();
        pending.push("win-1", vec!["one.csv".into()]).unwrap();
        pending.push("win-2", vec!["two.csv".into()]).unwrap();
        pending.remove("win-1");
        assert_eq!(pending.take("win-1").unwrap(), None);
        assert_eq!(pending.take("win-2").unwrap(), Some(vec!["two.csv".into()]));
    }
}
