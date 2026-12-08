import * as contract from "./contracts.js";

const invoke = window.tablebaseInvoke ?? (() =>
  Promise.reject(new Error("Tablebase commands are available only in the desktop app.")));

/** Add supplied paths, or open the native multi-select picker, in this window. */
export function addFiles(paths = null) {
  return invoke("add_files", { paths }).then(contract.environmentInfo);
}

/** Take the next Finder/drop delivery queued for this window, or null. */
export function takePendingFiles() {
  return invoke("take_pending_files");
}

/** Close one file in this window. Resolves to the updated EnvironmentInfo. */
export function closeFile(path) {
  return invoke("close_file", { path }).then(contract.environmentInfo);
}

/** Configure one file's SQL abbreviation and import options. */
export function configureFile(path, options, abbreviation) {
  return invoke("configure_file", { path, options, abbreviation }).then(contract.environmentInfo);
}

/** Current environment snapshot for this window. Resolves to EnvironmentInfo. */
export function envInfo() {
  return invoke("env_info").then(contract.environmentInfo);
}

/** Start an immutable query session and return its first page. */
export function startQuery(sql, pageSize) {
  return invoke("start_query", { sql, pageSize }).then(contract.queryPage);
}

/** Fetch one page from an existing immutable query session. */
export function fetchPage(queryId, page, pageSize) {
  return invoke("fetch_page", { queryId, page, pageSize }).then(contract.queryPage);
}

/** Total row count of a query session (full scan). */
export function countQuery(queryId) {
  return invoke("count_query", { queryId }).then(contract.queryCount);
}

/** Interrupt and release a superseded query session. */
export function cancelQuery(queryId) {
  return invoke("cancel_query", { queryId });
}

/** Export a query's full result set. Resolves to ExportInfo or null (cancelled). */
export function exportResults(queryId) {
  return invoke("export_results", { queryId }).then(contract.optionalExportInfo);
}

/** Close the calling window. */
export function closeWindow() {
  return invoke("close_window");
}

/** Quit the application. */
export function quit() {
  return invoke("quit");
}
