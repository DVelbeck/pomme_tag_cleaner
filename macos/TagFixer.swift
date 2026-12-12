import Cocoa
import WebKit
import Security

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    var window: NSWindow!
    var webView: WKWebView!
    var server: Process?
    var logHandle: FileHandle?
    var language = UserDefaults.standard.string(forKey: "language")
        ?? (Locale.preferredLanguages.first?.hasPrefix("fr") == true ? "fr" : "en")
    var settingsTextUpdate: (() -> Void)?
    func tr(_ fr: String, _ en: String) -> String { language == "fr" ? fr : en }
    let port = 8000
    var root: URL {
        Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("tagfixer_app")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        buildMenu()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 850),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Tag Fixer"
        window.delegate = self
        window.center()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(self, name: "settings")
        webView = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.autoresizingMask = [.width, .height]
        window.contentView = webView
        webView.loadHTMLString("<html><body style='background:#101315;color:#cafa78;font:20px system-ui;padding:50px'>Démarrage de Tag Fixer…</body></html>", baseURL: nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        probe { running in
            if running { self.openInterface() } else { self.startServer() }
        }
    }

    func buildMenu() {
        let menu = NSMenu()
        let item = NSMenuItem()
        menu.addItem(item)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: tr("Réglages…", "Settings…"), action: #selector(showSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: tr("Quitter Tag Fixer", "Quit Tag Fixer"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = appMenu
        let edit = NSMenuItem()
        menu.addItem(edit)
        let editMenu = NSMenu(title: tr("Édition", "Edit"))
        for (title, action, key) in [
            (tr("Copier", "Copy"), Selector(("copy:")), "c"),
            (tr("Coller", "Paste"), Selector(("paste:")), "v"),
            (tr("Tout sélectionner", "Select All"), Selector(("selectAll:")), "a")
        ] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        edit.submenu = editMenu
        NSApp.mainMenu = menu
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "settings" { showSettings() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url?.host == "127.0.0.1" else { return }
        if UserDefaults.standard.string(forKey: "language") == nil {
            webView.evaluateJavaScript("localStorage.getItem('tagfixer-language')") { value, _ in
                if let saved = value as? String, ["fr", "en"].contains(saved) {
                    self.language = saved
                }
                self.applyLanguage()
            }
        } else {
            applyLanguage()
        }
    }

    func applyLanguage() {
        UserDefaults.standard.set(language, forKey: "language")
        buildMenu()
        webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('tagfixer-language', {detail: '\(language)'}))", completionHandler: nil)
    }

    @objc func changeSettingsLanguage(_ sender: NSPopUpButton) {
        language = sender.indexOfSelectedItem == 0 ? "fr" : "en"
        applyLanguage()
        settingsTextUpdate?()
    }

    func probe(_ completion: @escaping (Bool) -> Void) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/status")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 2
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let valid = (response as? HTTPURLResponse)?.statusCode == 200 && object?["running"] is Bool
            DispatchQueue.main.async { completion(valid) }
        }.resume()
    }

    let credentialFields = [
        ("ACOUSTID_KEY", "Clé AcoustID", "AcoustID key"),
        ("DISCOGS_TOKEN", "Jeton Discogs", "Discogs token"),
        ("SPOTIFY_CLIENT_ID", "Spotify Client ID (facultatif)", "Spotify Client ID (optional)"),
        ("SPOTIFY_CLIENT_SECRET", "Spotify Client Secret (facultatif)", "Spotify Client Secret (optional)")
    ]

    func credential(_ name: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Tag Fixer",
            kSecAttrAccount as String: name,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @objc func showSettings() {
        _ = editSettings()
    }

    func editSettings() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Réglages de Tag Fixer"
        alert.informativeText = "Les clés sont conservées dans le Trousseau macOS. Les modifications prendront effet au prochain démarrage du serveur."
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 322))
        let languageLabel = NSTextField(labelWithString: tr("Langue", "Language"))
        languageLabel.frame = NSRect(x: 0, y: 290, width: 180, height: 20)
        view.addSubview(languageLabel)
        let languagePicker = NSPopUpButton(frame: NSRect(x: 210, y: 283, width: 210, height: 28))
        languagePicker.addItems(withTitles: ["Français", "English"])
        languagePicker.selectItem(at: language == "fr" ? 0 : 1)
        languagePicker.target = self
        languagePicker.action = #selector(changeSettingsLanguage(_:))
        view.addSubview(languagePicker)
        var labels: [NSTextField] = []
        var fields: [(String, NSSecureTextField)] = []
        for (index, item) in credentialFields.enumerated() {
            let y = 224 - CGFloat(index) * 62
            let label = NSTextField(labelWithString: tr(item.1, item.2))
            label.frame = NSRect(x: 0, y: y, width: 420, height: 20)
            view.addSubview(label)
            labels.append(label)
            let field = NSSecureTextField(frame: NSRect(x: 0, y: y - 28, width: 420, height: 26))
            field.stringValue = credential(item.0) ?? ""
            field.placeholderString = "Saisir la clé"
            view.addSubview(field)
            fields.append((item.0, field))
        }
        alert.accessoryView = view
        alert.addButton(withTitle: "Enregistrer")
        alert.addButton(withTitle: tr("Annuler", "Cancel"))
        settingsTextUpdate = { [weak self, weak alert] in
            guard let self = self, let alert = alert else { return }
            alert.messageText = self.tr("Réglages de Tag Fixer", "Tag Fixer Settings")
            alert.informativeText = self.tr(
                "Les clés sont conservées dans le Trousseau macOS. Les modifications prendront effet au prochain démarrage du serveur.",
                "Keys are stored in macOS Keychain. Key changes take effect the next time the server starts.")
            languageLabel.stringValue = self.tr("Langue", "Language")
            for (index, item) in self.credentialFields.enumerated() {
                labels[index].stringValue = self.tr(item.1, item.2)
                fields[index].1.placeholderString = self.tr("Saisir la clé", "Enter key")
            }
            alert.buttons[0].title = self.tr("Enregistrer", "Save")
            alert.buttons[1].title = self.tr("Annuler", "Cancel")
        }
        settingsTextUpdate?()
        defer { settingsTextUpdate = nil }
        alert.window.initialFirstResponder = languagePicker
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        for (name, field) in fields {
            let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "Tag Fixer",
                kSecAttrAccount as String: name
            ]
            var status: OSStatus
            if value.isEmpty {
                status = SecItemDelete(query as CFDictionary)
                if status == errSecItemNotFound { status = errSecSuccess }
            } else {
                let data = [kSecValueData as String: Data(value.utf8)]
                status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
                if status == errSecItemNotFound {
                    status = SecItemAdd(query.merging(data) { _, new in new } as CFDictionary, nil)
                }
            }
            if status != errSecSuccess {
                let error = NSAlert()
                error.messageText = tr("Enregistrement impossible", "Unable to save")
                error.informativeText = tr("Le Trousseau a refusé l’enregistrement (\(status)).", "Keychain refused to save the key (\(status)).")
                error.runModal()
                return false
            }
        }
        if server == nil,
           !(credential("ACOUSTID_KEY") ?? "").isEmpty,
           !(credential("DISCOGS_TOKEN") ?? "").isEmpty {
            probe { running in
                if running { self.openInterface() } else { self.startServer() }
            }
        }
        return true
    }

    func startServer() {
        let python = root.appendingPathComponent("venv/bin/python").path
        guard FileManager.default.isExecutableFile(atPath: python) else {
            fail("Place Tag Fixer.app à côté du dossier tagfixer_app contenant son environnement Python.")
            return
        }
        guard let acoustid = credential("ACOUSTID_KEY"), !acoustid.isEmpty,
              let discogs = credential("DISCOGS_TOKEN"), !discogs.isEmpty else {
            webView.loadHTMLString("<html><body style='background:#101315;color:#f0f4f3;font:18px system-ui;padding:50px'>Renseigne les clés AcoustID et Discogs dans Tag Fixer → Réglages… pour démarrer.</body></html>", baseURL: nil)
            showSettings()
            return
        }
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "PYTHONHOME")
        environment.removeValue(forKey: "PYTHONPATH")
        environment.removeValue(forKey: "VIRTUAL_ENV")
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["ACOUSTID_KEY"] = acoustid
        environment["DISCOGS_TOKEN"] = discogs
        for name in ["SPOTIFY_CLIENT_ID", "SPOTIFY_CLIENT_SECRET"] {
            environment[name] = credential(name)
        }
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Tag Fixer")
        do {
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let file = logs.appendingPathComponent("server.log")
            if !FileManager.default.fileExists(atPath: file.path) {
                FileManager.default.createFile(atPath: file.path, contents: nil)
            }
            logHandle = try FileHandle(forWritingTo: file)
            logHandle?.seekToEndOfFile()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [root.appendingPathComponent("start.sh").path]
            process.currentDirectoryURL = root
            process.environment = environment
            process.standardOutput = logHandle
            process.standardError = logHandle
            try process.run()
            server = process
            waitForServer(attempt: 0)
        } catch { fail(error.localizedDescription) }
    }

    func waitForServer(attempt: Int) {
        probe { running in
            if running {
                self.openInterface()
            } else if self.server?.isRunning != true || attempt >= 60 {
                self.fail("Le serveur n’a pas démarré. Consulte le journal ~/Library/Logs/Tag Fixer/server.log.")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.waitForServer(attempt: attempt + 1)
                }
            }
        }
    }

    func openInterface() {
        webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Tag Fixer"
        alert.informativeText = message
        alert.addButton(withTitle: tr("Confirmer", "Confirm"))
        alert.addButton(withTitle: tr("Annuler", "Cancel"))
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, ["https", "http"].contains(url.scheme ?? "") {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    func fail(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Tag Fixer"
        alert.informativeText = message
        alert.runModal()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if let process = server, process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? logHandle?.close()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
