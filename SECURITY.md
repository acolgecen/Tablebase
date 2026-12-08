# Tablebase security model

Tablebase treats SQL entered in its editor as trusted local-user input. The SQL
guardrail accepts exactly one parsed read-only query, and cached source databases
are attached to query connections with `READ_ONLY`.

This guarantee protects imported source data from SQL mutation. It is not an OS
sandbox for the SQL author: DuckDB table functions available in a query may read
other files that the current macOS user can access. Changing that policy would
remove existing DuckDB functionality, so external reads remain enabled.

The macOS webview loads bundled resources under a restrictive content security
policy. The native bridge accepts messages from Tablebase's main frame and
handles an explicit set of commands. AppKit presents the file dialogs, and the
Rust backend handles queries and exports.

Please report security issues privately to the repository owner rather than in a
public issue.
