//! Small, typed adapter around the bundled DuckDB C API.

use crate::error::{AppError, AppResult};
use libduckdb_sys as ffi;
use std::ffi::{CStr, CString, c_char, c_void};
use std::path::Path;
use std::ptr;
use std::sync::{Arc, Mutex};

pub struct Connection {
    raw: ffi::duckdb_connection,
    interrupt: Arc<InterruptHandle>,
    _database: Database,
}

struct Database(ffi::duckdb_database);
struct Config(ffi::duckdb_config);
struct InterruptState(ffi::duckdb_connection);

// DuckDB allows duckdb_interrupt from another thread. This pointer is used
// exclusively for interruption, with its lifetime serialized by the mutex.
unsafe impl Send for InterruptState {}

pub struct InterruptHandle(Mutex<InterruptState>);

impl InterruptHandle {
    pub fn interrupt(&self) {
        let state = self.0.lock().unwrap_or_else(|error| error.into_inner());
        if !state.0.is_null() {
            // The connection stays alive until this lock is released.
            unsafe { ffi::duckdb_interrupt(state.0) };
        }
    }
}

impl Connection {
    pub fn open(path: &Path) -> AppResult<Self> {
        Self::open_database(Some(path), false)
    }

    pub fn open_readonly(path: &Path) -> AppResult<Self> {
        Self::open_database(Some(path), true)
    }

    pub fn open_in_memory() -> AppResult<Self> {
        Self::open_database(None, false)
    }

    fn open_database(path: Option<&Path>, read_only: bool) -> AppResult<Self> {
        let path = path
            .map(|path| c_string(path.as_os_str().as_encoded_bytes()))
            .transpose()?;
        let path = path.as_ref().map_or(ptr::null(), |path| path.as_ptr());
        let config = Config::new(read_only)?;
        let mut database = Database(ptr::null_mut());
        let mut error = ptr::null_mut();

        // DuckDB initializes each output handle. The guards also cover failures.
        unsafe {
            if ffi::duckdb_open_ext(path, &mut database.0, config.0, &mut error)
                != ffi::DuckDBSuccess
            {
                let message = error_message(error, "Could not open the DuckDB database.");
                ffi::duckdb_free(error.cast());
                return Err(message);
            }
            let mut raw = ptr::null_mut();
            if ffi::duckdb_connect(database.0, &mut raw) != ffi::DuckDBSuccess {
                ffi::duckdb_disconnect(&mut raw);
                return Err(database_error("Could not connect to the DuckDB database."));
            }
            Ok(Self {
                raw,
                interrupt: Arc::new(InterruptHandle(Mutex::new(InterruptState(raw)))),
                _database: database,
            })
        }
    }

    pub fn interrupt_handle(&self) -> Arc<InterruptHandle> {
        Arc::clone(&self.interrupt)
    }

    pub fn execute_batch(&self, sql: &str) -> AppResult<()> {
        self.execute(sql).map(drop)
    }

    pub fn first<T>(&self, sql: &str, value: impl FnOnce(Row<'_>) -> AppResult<T>) -> AppResult<T> {
        Self::first_row(self.query(sql)?, value)
    }

    pub fn first_with_text<T>(
        &self,
        sql: &str,
        parameter: &str,
        value: impl FnOnce(Row<'_>) -> AppResult<T>,
    ) -> AppResult<T> {
        Self::first_row(self.prepare_and_query(sql, Some(parameter))?, value)
    }

    fn first_row<T>(
        mut rows: Rows<'_>,
        value: impl FnOnce(Row<'_>) -> AppResult<T>,
    ) -> AppResult<T> {
        let row = rows
            .next()?
            .ok_or_else(|| database_error("Query returned no rows."))?;
        value(row)
    }

    pub fn query(&self, sql: &str) -> AppResult<Rows<'_>> {
        self.prepare_and_query(sql, None)
    }

    fn prepare_and_query(&self, sql: &str, parameter: Option<&str>) -> AppResult<Rows<'_>> {
        let sql = c_string(sql.as_bytes())?;
        // DuckDB initializes the statement and result. Their guards also
        // destroy them if preparation, binding, or execution fails.
        unsafe {
            let mut statement = Statement(ptr::null_mut());
            if ffi::duckdb_prepare(self.raw, sql.as_ptr(), &mut statement.0) != ffi::DuckDBSuccess {
                return Err(error_message(
                    ffi::duckdb_prepare_error(statement.0),
                    "Could not prepare the DuckDB query.",
                ));
            }
            if let Some(text) = parameter
                && ffi::duckdb_bind_varchar_length(
                    statement.0,
                    1,
                    text.as_ptr().cast(),
                    text.len() as _,
                ) != ffi::DuckDBSuccess
            {
                return Err(database_error("Could not bind the DuckDB query parameter."));
            }
            let mut result = ResultHandle(std::mem::zeroed());
            if ffi::duckdb_execute_prepared(statement.0, &mut result.0) != ffi::DuckDBSuccess {
                return Err(error_message(
                    ffi::duckdb_result_error(&mut result.0),
                    "DuckDB query failed.",
                ));
            }
            let types = (0..ffi::duckdb_column_count(&mut result.0))
                .map(|column| ffi::duckdb_column_type(&mut result.0, column))
                .collect();
            Ok(Rows {
                result,
                types,
                chunk: Chunk(ptr::null_mut()),
                columns: Vec::new(),
                row: 0,
                row_count: 0,
                exhausted: false,
                _connection: std::marker::PhantomData,
            })
        }
    }

    fn execute(&self, sql: &str) -> AppResult<ResultHandle> {
        let sql = c_string(sql.as_bytes())?;
        // A zero-initialized result is valid input. DuckDB requires destroying
        // it after every call, even when execution fails.
        unsafe {
            let mut result = ResultHandle(std::mem::zeroed());
            if ffi::duckdb_query(self.raw, sql.as_ptr(), &mut result.0) != ffi::DuckDBSuccess {
                return Err(error_message(
                    ffi::duckdb_result_error(&mut result.0),
                    "DuckDB query failed.",
                ));
            }
            Ok(result)
        }
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        let mut state = self
            .interrupt
            .0
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        state.0 = ptr::null_mut();
        // The lock excludes interruption while we disconnect. The database is
        // dropped afterwards by Rust's field cleanup.
        unsafe { ffi::duckdb_disconnect(&mut self.raw) };
    }
}

impl Drop for Database {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { ffi::duckdb_close(&mut self.0) };
        }
    }
}

impl Config {
    fn new(read_only: bool) -> AppResult<Self> {
        let mut config = Self(ptr::null_mut());
        // DuckDB initializes the output handle and the guard owns it.
        if unsafe { ffi::duckdb_create_config(&mut config.0) } != ffi::DuckDBSuccess {
            return Err(database_error("Could not allocate DuckDB configuration."));
        }
        // Keep the previous Rust client's setting, including its HTTP user agent.
        config.set(c"duckdb_api", c"rust")?;
        if read_only {
            config.set(c"access_mode", c"READ_ONLY")?;
        }
        Ok(config)
    }

    fn set(&mut self, name: &CStr, value: &CStr) -> AppResult<()> {
        // The configuration and NUL-terminated inputs stay alive for the call.
        if unsafe { ffi::duckdb_set_config(self.0, name.as_ptr(), value.as_ptr()) }
            != ffi::DuckDBSuccess
        {
            return Err(database_error(format!(
                "Could not set DuckDB option {name:?}."
            )));
        }
        Ok(())
    }
}

impl Drop for Config {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { ffi::duckdb_destroy_config(&mut self.0) };
        }
    }
}

struct Statement(ffi::duckdb_prepared_statement);

impl Drop for Statement {
    fn drop(&mut self) {
        unsafe { ffi::duckdb_destroy_prepare(&mut self.0) };
    }
}

struct ResultHandle(ffi::duckdb_result);

impl Drop for ResultHandle {
    fn drop(&mut self) {
        unsafe { ffi::duckdb_destroy_result(&mut self.0) };
    }
}

struct Chunk(ffi::duckdb_data_chunk);

impl Drop for Chunk {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { ffi::duckdb_destroy_data_chunk(&mut self.0) };
        }
    }
}

pub struct Rows<'connection> {
    chunk: Chunk,
    result: ResultHandle,
    types: Vec<ffi::duckdb_type>,
    columns: Vec<Column>,
    row: usize,
    row_count: usize,
    exhausted: bool,
    _connection: std::marker::PhantomData<&'connection Connection>,
}

impl Rows<'_> {
    pub fn next(&mut self) -> AppResult<Option<Row<'_>>> {
        if self.exhausted {
            return Ok(None);
        }
        while self.row == self.row_count {
            self.columns.clear();
            // The prepared result is materialized. Each fetched chunk
            // owns its flattened vectors, which stay valid while the chunk lives.
            unsafe {
                self.chunk = Chunk(ffi::duckdb_fetch_chunk(self.result.0));
                if self.chunk.0.is_null() {
                    self.exhausted = true;
                    let error = ffi::duckdb_result_error(&mut self.result.0);
                    if !error.is_null() {
                        return Err(error_message(error, "Could not read the DuckDB result."));
                    }
                    return Ok(None);
                }
                self.row = 0;
                self.row_count = ffi::duckdb_data_chunk_get_size(self.chunk.0) as usize;
                self.columns
                    .extend(self.types.iter().enumerate().map(|(index, &kind)| {
                        let vector = ffi::duckdb_data_chunk_get_vector(self.chunk.0, index as _);
                        Column {
                            kind,
                            data: ffi::duckdb_vector_get_data(vector),
                            validity: ffi::duckdb_vector_get_validity(vector),
                        }
                    }));
            }
        }

        let index = self.row;
        self.row += 1;
        Ok(Some(Row {
            columns: &self.columns,
            index,
        }))
    }
}

struct Column {
    kind: ffi::duckdb_type,
    data: *mut c_void,
    validity: *const u64,
}

pub struct Row<'a> {
    columns: &'a [Column],
    index: usize,
}

impl Row<'_> {
    pub fn optional_text(&self, column: usize) -> AppResult<Option<String>> {
        let Some(data) = self.value(column, ffi::DUCKDB_TYPE_DUCKDB_TYPE_VARCHAR)? else {
            return Ok(None);
        };
        // This is a valid, non-null VARCHAR slot. The pointer returned for an
        // inline string borrows the local copy until we finish copying its bytes.
        unsafe {
            let mut text = *data.cast::<ffi::duckdb_string_t>().add(self.index);
            let len = ffi::duckdb_string_t_length(text) as usize;
            let data = ffi::duckdb_string_t_data(&mut text).cast::<u8>();
            let bytes = std::slice::from_raw_parts(data, len);
            let text =
                std::str::from_utf8(bytes).map_err(|error| database_error(error.to_string()))?;
            Ok(Some(text.to_owned()))
        }
    }

    pub fn text(&self, column: usize) -> AppResult<String> {
        self.optional_text(column)?
            .ok_or_else(|| database_error("Expected a text value, received NULL."))
    }

    pub fn int64(&self, column: usize) -> AppResult<i64> {
        let data = self
            .value(column, ffi::DUCKDB_TYPE_DUCKDB_TYPE_BIGINT)?
            .ok_or_else(|| database_error("Expected a BIGINT value, received NULL."))?;
        // The vector type and row validity were checked by value().
        Ok(unsafe { *data.cast::<i64>().add(self.index) })
    }

    pub fn boolean(&self, column: usize) -> AppResult<bool> {
        let data = self
            .value(column, ffi::DUCKDB_TYPE_DUCKDB_TYPE_BOOLEAN)?
            .ok_or_else(|| database_error("Expected a Boolean value, received NULL."))?;
        // The vector type and row validity were checked by value().
        Ok(unsafe { *data.cast::<u8>().add(self.index) } != 0)
    }

    fn value(&self, index: usize, kind: ffi::duckdb_type) -> AppResult<Option<*const c_void>> {
        let column = self
            .columns
            .get(index)
            .ok_or_else(|| database_error(format!("Result has no column at index {index}.")))?;
        if column.kind != kind {
            return Err(database_error(format!(
                "Column {index} has an unexpected DuckDB type."
            )));
        }
        // Rows::next creates this row within the live chunk's cardinality.
        let valid = column.validity.is_null()
            || unsafe { *column.validity.add(self.index / 64) & (1_u64 << (self.index % 64)) != 0 };
        Ok(valid.then_some(column.data))
    }
}

fn c_string(value: &[u8]) -> AppResult<CString> {
    CString::new(value).map_err(|_| database_error("DuckDB input contains a NUL byte."))
}

fn error_message(message: *const c_char, fallback: &str) -> AppError {
    if message.is_null() {
        database_error(fallback)
    } else {
        // The callers pass a DuckDB-owned C string and keep its owner alive.
        database_error(
            unsafe { CStr::from_ptr(message) }
                .to_string_lossy()
                .into_owned(),
        )
    }
}

fn database_error(message: impl Into<String>) -> AppError {
    AppError::Database(message.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_nulls_and_length_delimited_text_across_chunks() {
        let conn = Connection::open_in_memory().unwrap();
        let mut rows = conn.query(
            "SELECT i, CASE WHEN i % 4 = 0 THEN NULL WHEN i % 4 = 1 THEN ''              WHEN i % 4 = 2 THEN 'a' || chr(0) || 'b' ELSE 'héllo from DuckDB' END AS text              FROM range(4100) AS r(i)",
        ).unwrap();
        for index in 0..4100 {
            let row = rows.next().unwrap().unwrap();
            assert_eq!(row.int64(0).unwrap(), index);
            let expected = [None, Some(""), Some("a\0b"), Some("héllo from DuckDB")];
            assert_eq!(
                row.optional_text(1).unwrap().as_deref(),
                expected[(index % 4) as usize]
            );
        }
        assert!(rows.next().unwrap().is_none());
        assert!(rows.next().unwrap().is_none());
    }

    #[test]
    fn reports_prepare_and_execution_errors_and_stays_usable() {
        let conn = Connection::open_in_memory().unwrap();
        for sql in ["SELECT * FROM missing_table", "SELECT CAST('x' AS BIGINT)"] {
            assert!(matches!(conn.query(sql), Err(AppError::Database(_))));
        }
        assert_eq!(
            conn.first("SELECT 42::BIGINT", |row| row.int64(0)).unwrap(),
            42
        );
    }

    #[test]
    fn interrupts_an_active_query_from_another_thread() {
        use std::sync::mpsc::{RecvTimeoutError, channel};
        use std::time::{Duration, Instant};

        let (handle_tx, handle_rx) = channel();
        let (result_tx, result_rx) = channel();
        let worker = std::thread::spawn(move || {
            let conn = Connection::open_in_memory().unwrap();
            handle_tx.send(conn.interrupt_handle()).unwrap();
            let result = conn.query("SELECT sum(hash(i)) FROM range(10000000000) AS r(i)");
            result_tx
                .send(result.err().map(|error| error.to_string()))
                .unwrap();
        });

        let handle = handle_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        let message = loop {
            handle.interrupt();
            match result_rx.recv_timeout(Duration::from_millis(10)) {
                Ok(result) => break result,
                Err(RecvTimeoutError::Timeout) if Instant::now() < deadline => {}
                Err(error) => panic!("DuckDB did not report interruption: {error}"),
            }
        };
        worker.join().unwrap();
        assert!(message.unwrap().to_lowercase().contains("interrupt"));
    }

    #[test]
    fn interrupt_handle_remains_safe_after_disconnect() {
        let conn = Connection::open_in_memory().unwrap();
        let interrupt = conn.interrupt_handle();
        drop(conn);
        std::thread::spawn(move || interrupt.interrupt())
            .join()
            .unwrap();
    }
}
