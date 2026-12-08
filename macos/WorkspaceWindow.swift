import AppKit
import UniformTypeIdentifiers
import WebKit

enum Backend {
    static let ok = #"{"Ok":null}"#

    static func call(command: String, args: [String: Any] = [:], window: String = "") -> String {
        do {
            var request: [String: Any] = ["command": command]
            if !args.isEmpty { request["args"] = args }
            let data = try JSONSerialization.data(withJSONObject: request)
            let json = String(decoding: data, as: UTF8.self)
            return take(tablebase_call(window, json))
        } catch {
            return failure(error.localizedDescription)
        }
    }

    static func take(_ pointer: UnsafeMutablePointer<CChar>?) -> String {
        guard let pointer = pointer else { return failure("The Rust backend did not reply.") }
        defer { tablebase_free(pointer) }
        return String(cString: pointer)
    }

    static func value<T>(_ json: String, as type: T.Type) throws -> T {
        let envelope = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        if let value = envelope?["Ok"] as? T { return value }
        let error = envelope?["Err"] as? [String: Any]
        throw DesktopError(message: error?["message"] as? String ?? "Invalid desktop response.")
    }

    static func failure(_ message: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["Err": ["kind": "Internal", "message": message]])
        return String(decoding: data, as: UTF8.self)
    }
}

struct DesktopError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private enum ToolbarCommand: String, CaseIterable {
    case sidebar, open, reset, run, save

    var identifier: NSToolbarItem.Identifier { .init(rawValue) }

    var title: String {
        switch self {
        case .sidebar: return "File Sidebar"
        case .open: return "Open Files"
        case .reset: return "Reset"
        case .run: return "Run Query"
        case .save: return "Save CSV"
        }
    }

    var image: NSImage? {
        let symbol: String
        let fallback: NSImage.Name
        switch self {
        case .sidebar: (symbol, fallback) = ("sidebar.left", NSImage.listViewTemplateName)
        case .open: (symbol, fallback) = ("folder", NSImage.folderName)
        case .reset: (symbol, fallback) = ("arrow.counterclockwise", NSImage.refreshTemplateName)
        case .run: (symbol, fallback) = ("play.fill", NSImage.goRightTemplateName)
        case .save: (symbol, fallback) = ("square.and.arrow.down", NSImage.shareTemplateName)
        }
        if #available(macOS 11, *) {
            return NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        }
        return NSImage(named: fallback)
    }
}

// Keep the existing WebKit origin so upgraded installations retain their preferences.
private let appURL = URL(string: "tauri://localhost/index.html")!

final class WorkspaceWindow: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler, NSToolbarDelegate, NSToolbarItemValidation {
    let label: String
    private weak var app: TablebaseApp?
    private let webView: FileDropWebView
    private var closed = false
    private var canRunQuery = false
    private var canSaveResults = false
    private var hasWorkspace = false
    private var sidebarVisible = UserDefaults.standard.object(forKey: "tablebase.sidebar-visible") as? Bool ?? true
    private let queryToolbar = QueryToolbarTabs()
    private let queryTabsIdentifier = NSToolbarItem.Identifier("query-tabs")

    init(label: String, app: TablebaseApp) {
        self.label = label
        self.app = app
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(FrontendResources(), forURLScheme: appURL.scheme!)
        let request: String
        if #available(macOS 11, *) {
            request = "const send = (command, args) => window.webkit.messageHandlers.tablebase.postMessage({command, args});"
        } else {
            request = """
            let requestID = 0;
            const pending = new Map();
            window.tablebaseReply = (id, response) => {
                const complete = pending.get(id);
                pending.delete(id);
                if (complete) complete(response);
            };
            const send = (command, args) => new Promise(resolve => {
                const id = ++requestID;
                pending.set(id, resolve);
                window.webkit.messageHandlers.tablebase.postMessage({id, command, args});
            });
            """
        }
        let script = """
        \(request)
        window.tablebaseTheme = '\(app.theme)';
        window.tablebaseSidebarVisible = \(sidebarVisible);
        window.tablebaseInvoke = async function(command, args = {}) {
            const response = await send(command, args);
            const envelope = JSON.parse(response);
            if ("Err" in envelope) throw envelope.Err;
            return envelope.Ok;
        };
        """
        configuration.userContentController.addUserScript(WKUserScript(
            source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        let frame = NSRect(x: 0, y: 0, width: 1280, height: 820)
        webView = FileDropWebView(frame: frame, configuration: configuration)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Tablebase"
        window.contentMinSize = NSSize(width: 900, height: 600)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        super.init(window: window)
        window.delegate = self
        let toolbar = NSToolbar(identifier: "TablebaseWorkspace")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        if #available(macOS 11, *) { window.toolbarStyle = .unifiedCompact }
        window.toolbar = toolbar
        window.titleVisibility = .hidden
        queryToolbar.fit(windowWidth: frame.width)
        queryToolbar.onAction = { [weak self] action, id in
            guard let data = try? JSONSerialization.data(withJSONObject: [action.rawValue, id]) else { return }
            let detail = String(decoding: data, as: UTF8.self)
            self?.webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('tablebase:query-toolbar', {detail: \(detail)}))")
        }
        webView.navigationDelegate = self
        if #available(macOS 11, *) {
            webView.configuration.userContentController.addScriptMessageHandler(
                ReplyHandler(workspace: self), contentWorld: .page, name: "tablebase"
            )
        } else {
            webView.configuration.userContentController.add(self, name: "tablebase")
        }
        webView.fileDrop = { [weak self] in self?.queue(paths: $0) }
        webView.registerForDraggedTypes([.fileURL])
        webView.load(URLRequest(url: appURL))
    }

    required init?(coder: NSCoder) { nil }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        ToolbarCommand.allCases.map(\.identifier) + [queryTabsIdentifier, .flexibleSpace]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ToolbarCommand.sidebar.identifier, queryTabsIdentifier, .flexibleSpace,
         ToolbarCommand.open.identifier, ToolbarCommand.reset.identifier, ToolbarCommand.run.identifier,
         ToolbarCommand.save.identifier]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier == queryTabsIdentifier {
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = "Query Tabs"
            item.view = queryToolbar
            item.visibilityPriority = .high
            return item
        }
        guard let command = ToolbarCommand(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = command.title
        item.image = command.image
        item.toolTip = command == .sidebar ? sidebarTooltip
            : command == .run ? "Run Query (⌘↩)" : command.title
        if command == .sidebar || command == .save { item.visibilityPriority = .high }
        item.target = self
        item.action = #selector(performToolbarCommand(_:))
        item.isEnabled = validateToolbarItem(item)
        return item
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch ToolbarCommand(rawValue: item.itemIdentifier.rawValue) {
        case .open: return true
        case .sidebar: return hasWorkspace
        case .save: return canSaveResults
        case .reset, .run: return canRunQuery
        case nil: return true
        }
    }

    @objc private func performToolbarCommand(_ item: NSToolbarItem) {
        guard validateToolbarItem(item),
              let command = ToolbarCommand(rawValue: item.itemIdentifier.rawValue) else { return }
        if command == .sidebar {
            toggleSidebar()
        } else {
            webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('tablebase:toolbar-command', {detail: '\(command.rawValue)'}))")
        }
    }

    private var sidebarTooltip: String { sidebarVisible ? "Hide File Sidebar" : "Show File Sidebar" }

    func toggleSidebar() {
        guard hasWorkspace else { return }
        sidebarVisible.toggle()
        UserDefaults.standard.set(sidebarVisible, forKey: "tablebase.sidebar-visible")
        window?.toolbar?.items.first(where: { $0.itemIdentifier == ToolbarCommand.sidebar.identifier })?
            .toolTip = sidebarTooltip
        webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('tablebase:sidebar', {detail: \(sidebarVisible)}))")
    }

    func windowDidResize(_ notification: Notification) {
        if let width = window?.frame.width { queryToolbar.fit(windowWidth: width) }
    }

    func queue(paths: [String]) {
        guard !paths.isEmpty, !closed else { return }
        _ = Backend.call(command: "queue_files", args: ["paths": paths], window: label)
        dispatchEvent("tablebase:open-files")
    }

    func dispatchEvent(_ name: String) {
        webView.evaluateJavaScript("window.dispatchEvent(new Event('\(name)'))")
    }

    func setTheme(_ value: String) {
        webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('tablebase:appearance', {detail:'\(value)'}))")
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "tablebase")
        webView.stopLoading()
        _ = Backend.call(command: "close_window", window: label)
        app?.windowClosed(label)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.targetFrame?.isMainFrame == true && action.request.url == appURL ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let id = (message.body as? [String: Any])?["id"] as? UInt64 else { return }
        handleMessage(message) { [weak self] response in
            guard let self = self, !self.closed,
                  let data = try? JSONSerialization.data(withJSONObject: [response]) else { return }
            let argument = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            self.webView.evaluateJavaScript("window.tablebaseReply(\(id), \(argument)[0])")
        }
    }

    fileprivate func handleMessage(_ message: WKScriptMessage, reply: @escaping (String) -> Void) {
        guard !closed, message.frameInfo.isMainFrame, message.frameInfo.request.url == appURL,
              let body = message.body as? [String: Any], let command = body["command"] as? String,
              let args = body["args"] as? [String: Any] else {
            reply(Backend.failure("Invalid desktop message."))
            return
        }

        switch command {
        case "quit":
            reply(Backend.ok)
            DispatchQueue.main.async { self.app?.requestQuit() }
        case "close_window":
            reply(Backend.ok)
            DispatchQueue.main.async { self.close() }
        case "set_workspace_toolbar":
            guard let tabs = args["tabs"],
                  let data = try? JSONSerialization.data(withJSONObject: tabs),
                  let state = try? JSONDecoder().decode([QueryToolbarTab].self, from: data) else {
                reply(Backend.failure("Invalid query tabs.")); return
            }
            hasWorkspace = args["visible"] as? Bool ?? false
            canRunQuery = args["canRun"] as? Bool ?? false
            canSaveResults = args["canSave"] as? Bool ?? false
            queryToolbar.isHidden = !hasWorkspace
            queryToolbar.update(state)
            window?.toolbar?.validateVisibleItems()
            reply(Backend.ok)
        case "set_theme":
            app?.setTheme(args["theme"] as? String ?? "system")
            reply(Backend.ok)
        case "add_files" where args["paths"] is NSNull || args["paths"] == nil:
            guard let window = window else { reply(Backend.failure("This window has closed.")); return }
            let panel = NSOpenPanel()
            if #available(macOS 11, *) {
                panel.allowedContentTypes = ["csv", "tsv", "txt"].compactMap { UTType(filenameExtension: $0) }
            } else {
                panel.allowedFileTypes = ["csv", "tsv", "txt"]
            }
            panel.allowsMultipleSelection = true
            panel.beginSheetModal(for: window) { [weak self] result in
                guard let self = self else { reply(Backend.failure("This window has closed.")); return }
                let paths = result == .OK ? panel.urls.map(\.path) : []
                self.run(command, args: ["paths": paths], reply: reply)
            }
        case "export_results":
            guard let window = window, let queryID = args["queryId"] else {
                reply(Backend.failure("Missing query or window.")); return
            }
            let panel = NSSavePanel()
            if #available(macOS 11, *) { panel.allowedContentTypes = [.commaSeparatedText] }
            else { panel.allowedFileTypes = ["csv"] }
            panel.nameFieldStringValue = "results.csv"
            panel.beginSheetModal(for: window) { [weak self] result in
                guard let self = self, result == .OK, let url = panel.url else { reply(Backend.ok); return }
                self.run(command, args: ["queryId": queryID, "destination": url.path], reply: reply)
            }
        case "take_pending_files":
            reply(Backend.call(command: command, window: label))
        case "add_files", "close_file", "configure_file", "env_info", "start_query",
             "fetch_page", "count_query", "cancel_query":
            run(command, args: args, reply: reply)
        default:
            reply(Backend.failure("Unsupported desktop command."))
        }
    }

    private func run(_ command: String, args: [String: Any], reply: @escaping (String) -> Void) {
        guard !closed else { reply(Backend.failure("This window has closed.")); return }
        let label = label
        DispatchQueue.global(qos: .userInitiated).async {
            let response = Backend.call(command: command, args: args, window: label)
            DispatchQueue.main.async { reply(response) }
        }
    }
}

@available(macOS 11, *)
private final class ReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    private weak var workspace: WorkspaceWindow?

    init(workspace: WorkspaceWindow) { self.workspace = workspace }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let workspace = workspace else {
            replyHandler(Backend.failure("This window has closed."), nil)
            return
        }
        workspace.handleMessage(message) { replyHandler($0, nil) }
    }
}

private final class FileDropWebView: WKWebView {
    var fileDrop: (([String]) -> Void)?

    private func paths(from sender: NSDraggingInfo) -> [String] {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
        return (urls ?? []).map(\.path)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        paths(from: sender).isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { !paths(from: sender).isEmpty }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let paths = paths(from: sender)
        guard !paths.isEmpty else { return false }
        fileDrop?(paths)
        return true
    }
}

private final class FrontendResources: NSObject, WKURLSchemeHandler {
    private let root = Bundle.main.resourceURL!.appendingPathComponent("frontend", isDirectory: true)
    private let extensions = ["html": "text/html", "css": "text/css", "js": "text/javascript", "png": "image/png"]

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, url.host == appURL.host,
              let contentType = extensions[url.pathExtension] else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let parts = url.path.split(separator: "/")
        guard parts.allSatisfy({ $0 != "." && $0 != ".." && !$0.hasPrefix(".") }),
              let data = try? Data(contentsOf: root.appendingPathComponent(parts.joined(separator: "/"))) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let headers = [
            "Content-Type": contentType,
            "Access-Control-Allow-Origin": "*",
            "Content-Security-Policy": "default-src 'self'; img-src 'self'; style-src 'self'; script-src 'self'; object-src 'none'; base-uri 'none'"
        ]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
