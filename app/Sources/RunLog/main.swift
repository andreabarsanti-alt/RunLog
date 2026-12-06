import AppKit
import WebKit
import UniformTypeIdentifiers

/// Bridge: `window.webkit.messageHandlers.api.postMessage({method, path, body})` → Promise<JSON string>.
final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var app: AppDelegate?

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let msg = message.body as? [String: Any], let method = msg["method"] as? String,
              let path = msg["path"] as? String, let api = app?.api
        else { return replyHandler(nil, "Bad request") }
        var body: [String: Any] = [:]
        if let s = msg["body"] as? String, let d = s.data(using: .utf8),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { body = o }
        DispatchQueue.global(qos: .userInitiated).async {
            let result: (Any?, String?)
            do { result = (try api.handle(method: method, path: path, body: body), nil) }
            catch { result = (nil, error.localizedDescription) }
            DispatchQueue.main.async { replyHandler(result.0, result.1) }
        }
    }
}

/// Page errors and console.error go to the app's log (`log stream --process RunLog`).
final class PageLog: NSObject, WKScriptMessageHandler {
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        NSLog("page: %@", String(describing: message.body))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    var api: API?
    let bridge = Bridge()
    let pageLog = PageLog()
    static let dataRootKey = "dataRoot"
    static let defaultData = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("RunLogData")

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        bridge.app = self
        let ucc = WKUserContentController()
        ucc.addScriptMessageHandler(bridge, contentWorld: .page, name: "api")
        ucc.add(pageLog, name: "log")
        if ProcessInfo.processInfo.environment["RL_SNAPSHOT"] != nil {
            // Snapshots miss GPU-composited layers: draw the maps without 3D transforms while taking one.
            ucc.addUserScript(WKUserScript(source: "window.L_DISABLE_3D = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        ucc.addUserScript(WKUserScript(source: """
            window.addEventListener("error", e => window.webkit.messageHandlers.log.postMessage(`${e.message} @${e.filename}:${e.lineno}`));
            window.addEventListener("unhandledrejection", e => window.webkit.messageHandlers.log.postMessage(`unhandled: ${e.reason}`));
            const _ce = console.error; console.error = (...a) => { window.webkit.messageHandlers.log.postMessage(a.join(" ")); _ce(...a); };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let conf = WKWebViewConfiguration()
        conf.userContentController = ucc
        webView = WKWebView(frame: .zero, configuration: conf)
        webView.setValue(false, forKey: "drawsBackground")
        webView.uiDelegate = self
        if #available(macOS 13.3, *) { webView.isInspectable = true }   // Safari > Develop menu

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "RunLog"
        window.contentView = webView
        window.minSize = NSSize(width: 720, height: 500)
        window.setFrameAutosaveName("Main")
        if !window.setFrameUsingName("Main") { window.center() }
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // `--data <folder>`: use that folder for this launch only (testing on a copy); the saved choice stays.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--data"), i + 1 < args.count, open(dataRoot: URL(fileURLWithPath: args[i + 1]), remember: false) { return }
        if let saved = UserDefaults.standard.string(forKey: Self.dataRootKey), open(dataRoot: URL(fileURLWithPath: saved)) { return }
        if Git(root: Self.defaultData).isRepo, open(dataRoot: Self.defaultData) { return }
        chooseDataFolder(firstRun: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    // MARK: page dialogs

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert(); a.messageText = message; a.runModal(); completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let lines = message.components(separatedBy: "\n\n")
        let a = NSAlert()
        a.messageText = lines.first ?? message
        a.informativeText = lines.dropFirst().joined(separator: "\n\n")
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        completionHandler(a.runModal() == .alertFirstButtonReturn)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let a = NSAlert()
        a.messageText = prompt
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = defaultText ?? ""
        a.accessoryView = field
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        completionHandler(a.runModal() == .alertFirstButtonReturn ? field.stringValue : nil)
    }

    // MARK: data folder

    @discardableResult
    func open(dataRoot: URL, remember: Bool = true) -> Bool {
        guard FileManager.default.fileExists(atPath: dataRoot.path) else { return false }
        let a = API(root: dataRoot, webDir: webDir)
        a.onChange = { [weak self] in DispatchQueue.main.async { self?.notifyPage() } }
        a.openURL = { NSWorkspace.shared.open($0) }
        a.chooseFolder = { message, prompt, create, files in
            var picked: URL?
            let pick = {
                let p = NSOpenPanel()
                p.canChooseDirectories = true; p.canChooseFiles = files; p.canCreateDirectories = create
                if files { p.allowedContentTypes = [.zip]; p.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first }
                p.message = message; p.prompt = prompt
                if p.runModal() == .OK { picked = p.url }
            }
            if Thread.isMainThread { pick() } else { DispatchQueue.main.sync(execute: pick) }
            return picked
        }
        api = a
        if remember { UserDefaults.standard.set(dataRoot.path, forKey: Self.dataRootKey) }
        loadPage()
        return true
    }

    @objc func chooseDataFolderMenu(_ sender: Any?) { chooseDataFolder(firstRun: false) }

    func chooseDataFolder(firstRun: Bool) {
        let a = NSAlert()
        a.messageText = firstRun ? "Where is your RunLog data?" : "Change data folder"
        a.informativeText = "RunLog's data lives in a branch of your own private repository on GitHub. "
            + "Choose a folder where it is already checked out (e.g. RunLogData in your home folder), or clone it from GitHub."
        a.addButton(withTitle: "Clone from GitHub…")
        a.addButton(withTitle: "Choose Folder…")
        a.addButton(withTitle: firstRun ? "Quit" : "Cancel")
        switch a.runModal() {
        case .alertFirstButtonReturn: cloneDataRepo(firstRun: firstRun)
        case .alertSecondButtonReturn:
            let p = NSOpenPanel()
            p.canChooseDirectories = true; p.canChooseFiles = false
            p.message = "Choose your RunLogData folder"
            if p.runModal() == .OK, let url = p.url {
                if !open(dataRoot: url) { chooseDataFolder(firstRun: firstRun) }
            } else if firstRun { chooseDataFolder(firstRun: true) }
        default: if firstRun { NSApp.terminate(nil) }
        }
    }

    func cloneDataRepo(firstRun: Bool) {
        let a = NSAlert()
        a.messageText = "Clone RunLog data"
        a.informativeText = "Your private data repository and the branch for RunLog."
        let (box, field, branchField) = repoFields(url: DataRepo.url, branch: DataRepo.branch)
        a.accessoryView = box
        a.addButton(withTitle: "Next…")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return chooseDataFolder(firstRun: firstRun) }
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.message = "Choose where to put the RunLogData folder (not Desktop or Documents if they are in iCloud)"
        p.prompt = "Clone Here"
        p.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard p.runModal() == .OK, let parent = p.url else { return chooseDataFolder(firstRun: firstRun) }
        let dest = parent.appendingPathComponent("RunLogData")
        DataRepo.url = field.stringValue.trimmingCharacters(in: .whitespaces)
        DataRepo.branch = branchField.stringValue.trimmingCharacters(in: .whitespaces)
        do {
            try Git.clone(DataRepo.url, into: dest)
            open(dataRoot: dest)
        } catch {
            alert("Clone failed", error.localizedDescription
                  + "\n\nFor a private repository, sign in to GitHub first (for example with `gh auth login` in Terminal).")
            chooseDataFolder(firstRun: firstRun)
        }
    }

    /// URL and branch fields for the data repository.
    func repoFields(url: String, branch: String) -> (NSView, NSTextField, NSTextField) {
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 56))
        let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 420, height: 24))
        field.placeholderString = "https://github.com/you/your-data-repo.git"
        field.stringValue = url
        let branchField = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        branchField.placeholderString = "branch"
        branchField.stringValue = branch
        box.addSubview(field); box.addSubview(branchField)
        return (box, field, branchField)
    }

    /// Shows the data folder's repository and branch; changes the repository URL (e.g. after renaming it).
    @objc func editDataRepo(_ sender: Any?) {
        guard let root = api?.root else { return }
        let git = Git(root: root)
        let current = (try? git.run("remote", "get-url", "origin"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? DataRepo.url
        let branch = (try? git.run("rev-parse", "--abbrev-ref", "HEAD"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? DataRepo.branch
        let a = NSAlert()
        a.messageText = "Data repository"
        a.informativeText = "Where Sync pushes and pulls this data folder (\(root.path)). The branch is fixed for an existing folder."
        let (box, field, branchField) = repoFields(url: current, branch: branch)
        branchField.isEditable = false
        a.accessoryView = box
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let url = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return }
        do {
            if url != current { _ = try git.run("remote", "set-url", "origin", url) }
            DataRepo.url = url; DataRepo.branch = branch
        } catch { alert("Could not change the repository", error.localizedDescription) }
    }

    @objc func revealDataFolder(_ sender: Any?) {
        if let root = api?.root { NSWorkspace.shared.activateFileViewerSelecting([root]) }
    }

    // MARK: page

    var webDir: URL {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: r.appendingPathComponent("index.html").path) { return r }
        // `swift run` during development: the repo's visualizer/ folder.
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../visualizer").standardizedFileURL
    }

    /// `--route "#/records"` opens a view at launch. RL_SNAPSHOT=<file.png> saves a picture of the window
    /// after RL_WAIT seconds (default 5) and quits: for checking layouts.
    func loadPage() {
        var url = webDir.appendingPathComponent("index.html")
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--route"), i + 1 < args.count, let u = URL(string: url.absoluteString + args[i + 1]) { url = u }
        webView.loadFileURL(url, allowingReadAccessTo: webDir)
        if let shot = ProcessInfo.processInfo.environment["RL_SNAPSHOT"] {
            let wait = Double(ProcessInfo.processInfo.environment["RL_WAIT"] ?? "5") ?? 5
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                // RL_EVAL=<js>: print what the page says (e.g. how many map tiles loaded) before the picture.
                if let js = ProcessInfo.processInfo.environment["RL_EVAL"] {
                    self?.webView.evaluateJavaScript(js) { r, e in print("eval:", r ?? "nil", e.map { "\($0)" } ?? "") }
                }
                self?.webView.takeSnapshot(with: nil) { img, _ in
                    if let img, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                       let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: shot))
                    }
                    NSApp.terminate(nil)
                }
            }
        }
    }

    @objc func reload(_ sender: Any?) { api?.invalidate(); loadPage() }

    func notifyPage() { webView?.evaluateJavaScript("window.onDataChanged && window.onDataChanged()") }

    @objc func go(_ sender: NSMenuItem) {
        if let route = sender.representedObject as? String { webView?.evaluateJavaScript("location.hash = '\(route)'") }
        window?.makeKeyAndOrderFront(nil)
    }

    @objc func importStrava(_ sender: Any?) { webView?.evaluateJavaScript("window.actions && window.actions.importStrava()") }
    @objc func importSmashrun(_ sender: Any?) { webView?.evaluateJavaScript("window.actions && window.actions.importSmashrun()") }
    @objc func importHealth(_ sender: Any?) { webView?.evaluateJavaScript("window.actions && window.actions.importHealth()") }
    @objc func importRuntastic(_ sender: Any?) { webView?.evaluateJavaScript("window.actions && window.actions.importRuntastic()") }
    @objc func exportPage(_ sender: Any?) { webView?.evaluateJavaScript("window.actions && window.actions.exportPage()") }
    @objc func syncData(_ sender: Any?) { webView?.evaluateJavaScript("window.actions && window.actions.sync()") }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }

    /// Downloads the release, replaces the app in /Applications and restarts it.
    func installUpdate(_ u: UpdateInfo) {
        DispatchQueue.global(qos: .userInitiated).async {
            do { Update.relaunch(try Update.install(u)) }
            catch {
                DispatchQueue.main.async {
                    let a = NSAlert(); a.messageText = "Could not install RunLog \(u.latest ?? "")"
                    a.informativeText = error.localizedDescription; a.runModal()
                }
            }
        }
    }

    @objc func checkForUpdates(_ sender: Any?) {
        DispatchQueue.global(qos: .userInitiated).async {
            let u = Update.check()
            DispatchQueue.main.async {
                let a = NSAlert()
                if u.newer, let latest = u.latest {
                    a.messageText = "RunLog \(latest) is available"
                    a.informativeText = "You have \(u.current).\n\n\(u.notes ?? "")"
                    a.addButton(withTitle: "Download & Install"); a.addButton(withTitle: "Later")
                    if a.runModal() == .alertFirstButtonReturn { self.installUpdate(u) }
                } else {
                    a.messageText = u.error != nil ? "Could not check for updates" : "RunLog is up to date"
                    a.informativeText = u.error ?? "Version \(u.current)\(u.latest.map { " (latest release: \($0))" } ?? "")."
                    a.runModal()
                }
            }
        }
    }

    // MARK: menu

    func buildMenu() {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let host = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            host.submenu = m
            main.addItem(host)
        }
        func item(_ t: String, _ a: Selector?, _ k: String = "", mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            return i
        }
        func route(_ t: String, _ r: String, _ k: String) -> NSMenuItem {
            let i = item(t, #selector(go(_:)), k); i.representedObject = r; return i
        }
        sub("RunLog", [
            item("About RunLog", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(checkForUpdates(_:))),
            .separator(),
            item("Change Data Folder…", #selector(chooseDataFolderMenu(_:))),
            item("Data Repository…", #selector(editDataRepo(_:))),
            item("Show Data Folder in Finder", #selector(revealDataFolder(_:))),
            .separator(),
            item("Hide RunLog", #selector(NSApplication.hide(_:)), "h"),
            item("Quit RunLog", #selector(NSApplication.terminate(_:)), "q"),
        ])
        sub("File", [
            item("Import Apple Health Export…", #selector(importHealth(_:)), "i"),
            item("Import Strava Archive…", #selector(importStrava(_:)), ""),
            item("Import Smashrun Export (Nike Run Club)…", #selector(importSmashrun(_:)), ""),
            item("Import Runtastic Export…", #selector(importRuntastic(_:)), ""),
            item("Export Page for Phone…", #selector(exportPage(_:)), "e"),
            .separator(),
            item("Sync", #selector(syncData(_:)), "s"),
        ])
        sub("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", mods: [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        sub("View", [
            route("Overview", "#/", "1"), route("Activities", "#/activities", "2"),
            route("Personal Bests", "#/records", "3"), route("Intervals", "#/intervals", "4"),
            route("Heatmap", "#/heatmap", "5"), route("Years", "#/years", "6"),
            .separator(),
            item("Reload", #selector(reload(_:)), "r"),
        ])
        sub("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        NSApp.mainMenu = main
    }
}

/// Headless use (data folder from the app's settings, or `--data <folder>`):
///   --import-runtastic <folder>   import an export and commit
///   --import-health <zip|folder>  import an Apple Health export and commit
///   --import-strava <folder|zip>  import a Strava archive (fills what Health misses) and commit
///   --import-smashrun <folder|zip> import a Smashrun export (Nike Run Club TCX files) the same way
///   --api /api/...                what the page receives (add --post '<json>' to send a POST)
///   --export <folder>             write the static page (as File > Export Page for Phone)
func runCLI() -> Never {
    let args = CommandLine.arguments
    func opt(_ k: String) -> String? { args.firstIndex(of: k).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    let root = opt("--data") ?? UserDefaults.standard.string(forKey: AppDelegate.dataRootKey) ?? AppDelegate.defaultData.path
    let web = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../visualizer").standardizedFileURL
    let bundled = Bundle.main.resourceURL?.appendingPathComponent("web")
    let webDir = bundled.flatMap { FileManager.default.fileExists(atPath: $0.appendingPathComponent("index.html").path) ? $0 : nil } ?? web
    let api = API(root: URL(fileURLWithPath: (root as NSString).expandingTildeInPath), webDir: webDir)
    do {
        if let f = opt("--import-runtastic") {
            let r = try api.importRuntastic(URL(fileURLWithPath: (f as NSString).expandingTildeInPath))
            print("\(r.merge.new) new, \(r.merge.updated) updated, \(r.merge.same) already there"
                  + (r.skipped.isEmpty ? "" : "; skipped sport types \(r.skipped)") + (r.committed ? " — committed" : ""))
            exit(0)
        }
        if let f = opt("--import-strava") ?? opt("--import-smashrun") {
            let t = Date()
            let u = URL(fileURLWithPath: (f as NSString).expandingTildeInPath)
            let r = try (opt("--import-strava") != nil ? api.importStrava : api.importSmashrun)(u) {
                FileHandle.standardError.write(Data("  \($0)\n".utf8))
            }
            print(try JSON.string(r, pretty: true))
            print("in \(Int(Date().timeIntervalSince(t))) s")
            exit(0)
        }
        if let f = opt("--import-health") {
            let t = Date()
            let r = try api.importHealth(URL(fileURLWithPath: (f as NSString).expandingTildeInPath)) {
                FileHandle.standardError.write(Data("  \($0)\n".utf8))
            }
            print("\(r.merge.new) new, \(r.merge.updated) updated, \(r.merge.same) already there, \(r.duplicates) duplicates"
                  + " in \(Int(Date().timeIntervalSince(t))) s" + (r.committed ? " — committed" : ""))
            print("skipped workout types: \(r.skipped.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
            exit(0)
        }
        if let d = opt("--export") { print(try api.export(to: URL(fileURLWithPath: (d as NSString).expandingTildeInPath))); exit(0) }
        if let path = opt("--api") {
            let post = opt("--post").flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            print(try api.handle(method: post == nil ? "GET" : "POST", path: path, body: post ?? [:]))
            exit(0)
        }
    } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    print("Unknown option"); exit(2)
}

if ["--import-runtastic", "--import-health", "--import-strava", "--import-smashrun", "--api", "--export"].contains(where: CommandLine.arguments.contains) { runCLI() }
if let o = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--") && !["--route", "--data"].contains($0) }) {
    print("Unknown option \(o)"); exit(2)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
