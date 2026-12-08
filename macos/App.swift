import AppKit
import WebKit

@main
final class TablebaseApp: NSObject, NSApplicationDelegate {
    private var workspaces: [String: WorkspaceWindow] = [:]
    private var lastWorkspace: NSRect?
    private var quitApproved = false
    private var updateRunning = false
    private(set) var theme: String = {
        let saved = UserDefaults.standard.string(forKey: "tablebase.theme") ?? "system"
        return ["light", "dark"].contains(saved) ? saved : "system"
    }()

    static func main() {
        let application = NSApplication.shared
        let delegate = TablebaseApp()
        application.setActivationPolicy(.regular)
        application.delegate = delegate
        application.run()
        withExtendedLifetime(delegate) {}
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        setTheme(theme)
        DispatchQueue.main.async {
            if self.workspaces.isEmpty { self.newWindow() }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let paths = urls.filter(\.isFileURL).map(\.path)
        if !paths.isEmpty { createWindow(paths: paths) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitApproved || workspaces.isEmpty { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Quit Tablebase?"
        alert.informativeText = "Are you sure you want to quit? All open query tabs and results will be closed."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    @objc func requestQuit() { NSApp.terminate(self) }
    @objc func newWindow() { createWindow(paths: []) }
    @objc func toggleFileSidebar() { focusedWorkspace?.toggleSidebar() }
    @objc func newQueryTab() { focusedWorkspace?.dispatchEvent("tablebase:new-query-tab") }
    @objc func closeQueryTab() {
        focusedWorkspace?.dispatchEvent("tablebase:close-query-tab")
    }

    private func createWindow(paths: [String]) {
        do {
            let label = try Backend.value(Backend.call(command: "new_window"), as: String.self)
            let workspace = WorkspaceWindow(label: label, app: self)
            workspaces[label] = workspace
            workspace.queue(paths: paths)
            setTheme(theme)
            if let frame = lastWorkspace {
                workspace.window?.cascadeTopLeft(from: NSPoint(x: frame.minX, y: frame.maxY))
            } else {
                workspace.window?.center()
            }
            lastWorkspace = workspace.window?.frame
            workspace.showWindow(self)
            if #available(macOS 14, *) { NSApp.activate() }
            else { NSApp.activate(ignoringOtherApps: true) }
        } catch {
            present(title: "Couldn’t Open Tablebase", details: error.localizedDescription, style: .critical)
        }
    }

    func windowClosed(_ label: String) {
        workspaces.removeValue(forKey: label)
        DispatchQueue.main.async {
            if self.workspaces.isEmpty {
                self.quitApproved = true
                NSApp.terminate(self)
            }
        }
    }

    private var focusedWorkspace: WorkspaceWindow? {
        workspaces.values.first { $0.window === NSApp.keyWindow }
    }

    func setTheme(_ value: String) {
        let next = ["light", "dark"].contains(value) ? value : "system"
        let changed = theme != next
        theme = next
        if changed {
            UserDefaults.standard.set(next, forKey: "tablebase.theme")
            for workspace in workspaces.values { workspace.setTheme(next) }
        }
        let dark: NSAppearance.Name
        if #available(macOS 10.14, *) { dark = .darkAqua } else { dark = .vibrantDark }
        let appearance = next == "light" ? NSAppearance(named: .aqua)
            : next == "dark" ? NSAppearance(named: dark) : nil
        if #available(macOS 10.14, *) {
            NSApp.appearance = appearance
        } else {
            for workspace in workspaces.values { workspace.window?.appearance = appearance }
        }
    }

    @objc func checkForUpdates() {
        guard !updateRunning else { return }
        guard let updater = UpdateClient(bundle: .main) else {
            present(title: "Updates Unavailable", details: "This build does not have a signed update feed configured.")
            return
        }
        updateRunning = true
        updater.check { result in
            switch result {
            case .success(nil):
                self.updateRunning = false
                self.present(title: "You’re Up to Date", details: "Tablebase \(updater.currentVersion) is the latest version available to this Mac.")
            case .success(let release?):
                self.present(
                    title: "Tablebase Update Available",
                    details: "Tablebase \(release.version) is available. You’re running \(updater.currentVersion). Installing the update will restart Tablebase and close all open query tabs and results.",
                    primary: "Update and Restart", cancel: "Later"
                ) { confirmed in
                    guard confirmed else {
                        self.updateRunning = false
                        return
                    }
                    updater.install(release) { result in
                        self.updateRunning = false
                        switch result {
                        case .success:
                            self.quitApproved = true
                            NSApp.terminate(self)
                        case .failure(let error):
                            NSLog("Tablebase update failed: %@", error.localizedDescription)
                            self.present(title: "Update Failed", details: "Tablebase could not download, verify, or install the update. \(error.localizedDescription)", style: .critical)
                        }
                    }
                }
            case .failure(let error):
                self.updateRunning = false
                NSLog("Tablebase update check failed: %@", error.localizedDescription)
                self.present(title: "Couldn’t Check for Updates", details: "Tablebase could not reach a valid update feed. Try again later.", style: .critical)
            }
        }
    }

    private func present(
        title: String, details: String, style: NSAlert.Style = .informational,
        primary: String = "OK", cancel: String? = nil, done: @escaping (Bool) -> Void = { _ in }
    ) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = details
        alert.addButton(withTitle: primary)
        if let cancel = cancel { alert.addButton(withTitle: cancel) }
        if let window = (focusedWorkspace ?? workspaces.values.first)?.window {
            alert.beginSheetModal(for: window) { done($0 == .alertFirstButtonReturn) }
        } else {
            done(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    private func installMenus() {
        let main = NSMenu()
        NSApp.mainMenu = main

        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "", target: AnyObject? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = target
            menu.addItem(item)
            return item
        }

        let application = submenu("Tablebase")
        _ = add(application, "About Tablebase", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp)
        _ = add(application, "Check for Updates…", #selector(checkForUpdates), target: self)
        application.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        application.addItem(services)
        application.addItem(.separator())
        _ = add(application, "Hide Tablebase", #selector(NSApplication.hide(_:)), "h", target: NSApp)
        add(application, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", target: NSApp)
            .keyEquivalentModifierMask = [.command, .option]
        application.addItem(.separator())
        _ = add(application, "Quit Tablebase", #selector(requestQuit), "q", target: self)

        let file = submenu("File")
        _ = add(file, "New Window", #selector(newWindow), "n", target: self)
        _ = add(file, "New Query Tab", #selector(newQueryTab), "t", target: self)
        _ = add(file, "Close Query Tab", #selector(closeQueryTab), "w", target: self)

        let edit = submenu("Edit")
        _ = add(edit, "Undo", Selector(("undo:")), "z")
        add(edit, "Redo", Selector(("redo:")), "z").keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        _ = add(edit, "Cut", #selector(NSText.cut(_:)), "x")
        _ = add(edit, "Copy", #selector(NSText.copy(_:)), "c")
        _ = add(edit, "Paste", #selector(NSText.paste(_:)), "v")
        _ = add(edit, "Select All", #selector(NSText.selectAll(_:)), "a")

        let view = submenu("View")
        add(view, "Toggle File Sidebar", #selector(toggleFileSidebar), "s", target: self)
            .keyEquivalentModifierMask = [.command, .option]

        let window = submenu("Window")
        NSApp.windowsMenu = window
        _ = add(window, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        _ = add(window, "Zoom", #selector(NSWindow.performZoom(_:)))
    }
}
