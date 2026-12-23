import AppKit

/// Runs `body` on the main thread (see onMainThread), where the window and
/// the menus may be used.
func onMain(_ body: @escaping @Sendable @MainActor () -> Void) {
    onMainThread {
        MainActor.assumeIsolated {
            body()
        }
    }
}

/// The app: starts Potion Zeitgeist when it opens, opens it in the browser,
/// offers backups in its menu and stops everything when it quits. The work
/// itself (Engine) runs one step after another on a background queue.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private enum State {
        case starting, running, busy, failed, stopping
    }

    private static let helpURL = "https://github.com/SiggiJava/potion_zeitgeist/releases/tag/mac-app"

    private let paths: Paths
    private let engine: Engine
    private let status: StatusWindow
    private let queue = DispatchQueue(label: "io.github.siggijava.potion-zeitgeist.engine", qos: .userInitiated)
    private var state = State.starting
    private var url = ""
    private var stopFinished = false
    private var openBrowserOnStart = true
    private var selfTestActionDone = false
    private var activity: NSObjectProtocol?
    private var signalSources: [DispatchSourceSignal] = []
    private var timer: Timer?

    override init() {
        let paths = Paths.standard()
        self.paths = paths
        engine = Engine(paths: paths)
        status = StatusWindow()
        super.init()
    }

    // MARK: Life cycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Files the app and its programs create are private to this user.
        _ = umask(0o077)
        buildMenus()
        installSignalHandlers()
        // Keeps macOS from slowing the server down while the app is hidden.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Potion Zeitgeist runs its server")
        NotificationCenter.default.addObserver(
            self, selector: #selector(processEnded(_:)), name: .engineProcessEnded, object: nil)
        timer = Timer.scheduledTimer(
            timeInterval: 3600, target: self, selector: #selector(hourly(_:)), userInfo: nil, repeats: true)

        do {
            try FileManager.default.createDirectory(at: paths.run, withIntermediateDirectories: true)
        } catch {
            showFatal(LauncherError(
                message: t("Der Datenordner kann nicht angelegt werden.", "Cannot create the data folder."),
                details: "\(paths.home.path)\n\(error.localizedDescription)"))
            return
        }
        guard engine.lockInstance() else {
            alreadyRunning()
            return
        }
        prepareLogs()
        logInfo("Potion Zeitgeist \(appVersion) starts (macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(architecture))")
        start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if stopFinished { return .terminateNow }
        guard state != .stopping else { return .terminateCancel }
        state = .stopping
        timer?.invalidate()
        logInfo("Stopping")
        status.showProgress(t("Potion Zeitgeist wird beendet …", "Stopping Potion Zeitgeist …"))
        let engine = self.engine
        DispatchQueue.global(qos: .userInitiated).async {
            engine.stopAll()
            onMain { self.stopped() }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    /// A click on the Dock icon: open the app in the browser, or show what
    /// it is doing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if state == .running && !status.isVisible {
            openInBrowser(nil)
        } else {
            status.show()
        }
        return false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(item(t("Im Browser öffnen", "Open in Browser"), #selector(openInBrowser(_:))))
        menu.addItem(item(t("Datensicherung erstellen", "Create Backup"), #selector(createBackup(_:))))
        return menu
    }

    private func stopped() {
        stopFinished = true
        logInfo("Stopped")
        SelfTest.report("stopped")
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    /// Quits like the Quit menu item does, in a fresh turn of the main loop.
    private func quitSoon() {
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }

    /// Logging out, `kill` or Ctrl-C in Terminal: quit properly, so the
    /// database and the server stop too.
    private func installSignalHandlers() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            // A handler that does nothing instead of ignoring the signal, so
            // the programs the app starts get the default handling back.
            _ = signal(number) { _ in }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                onMain { self.quitFromSignal() }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func quitFromSignal() {
        logInfo("Quitting (signal)")
        if NSApp.modalWindow != nil {
            NSApp.abortModal()
        }
        quitSoon()
    }

    /// Another copy of the app runs with the same data: show that one.
    private func alreadyRunning() {
        if SelfTest.isActive {
            SelfTest.report("already-running")
        } else {
            let saved = try? String(contentsOf: paths.home.appendingPathComponent("port"), encoding: .utf8)
            let port = saved.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? Engine.defaultPort
            if let address = URL(string: "http://localhost:\(port)/") {
                NSWorkspace.shared.open(address)
            }
        }
        stopFinished = true
        quitSoon()
    }

    // MARK: Start

    private func start(skipBackup: Bool = false, stopFirst: Bool = false) {
        state = .starting
        status.showProgress(t("Potion Zeitgeist wird gestartet …", "Starting Potion Zeitgeist …"))
        let engine = self.engine
        queue.async {
            if stopFirst {
                engine.stopServer()
                engine.stopDatabase()
            }
            let outcome: Result<StartResult, Error>
            do {
                outcome = .success(try engine.start(skipBackup: skipBackup, progress: { text in
                    onMain { self.progress(text) }
                }))
            } catch {
                outcome = .failure(error)
            }
            onMain { self.startFinished(outcome) }
        }
    }

    private func progress(_ text: String) {
        guard state == .starting || state == .busy else { return }
        status.showProgress(text)
    }

    private func startFinished(_ outcome: Result<StartResult, Error>) {
        guard state == .starting else { return }
        switch outcome {
        case .success(let result):
            state = .running
            url = result.url
            logInfo("Potion Zeitgeist runs at \(result.url)")
            if let backup = result.backup {
                SelfTest.report("backup-auto \(backup.path)")
            }
            SelfTest.report("socket \(paths.socketDir.path)")
            SelfTest.report("ready \(result.url)")
            status.close()
            if openBrowserOnStart {
                openBrowserOnStart = false
                openInBrowser(nil)
            }
            runSelfTestAction()
        case .failure(let error):
            if error is Cancelled { return }
            state = .failed
            showStartError(launcherError(error))
        }
    }

    private func showStartError(_ error: LauncherError) {
        logInfo("Start failed: \(error.message)\n\(error.details)")
        SelfTest.report("error \(error.message)")
        if error.backupFailed {
            status.showMessage(
                t("Die Datensicherung vor dem Start ist fehlgeschlagen.", "The backup before the start failed."),
                t("Sie können Potion Zeitgeist ohne diese Datensicherung starten oder es erneut versuchen.",
                  "You can start Potion Zeitgeist without this backup or try again."),
                details: error.details,
                buttons: [
                    StatusWindow.Button(title: t("Ohne Datensicherung starten", "Start Without Backup")) {
                        self.start(skipBackup: true)
                    },
                    StatusWindow.Button(title: t("Erneut versuchen", "Try Again")) { self.start() },
                    StatusWindow.Button(title: t("Beenden", "Quit")) { self.quitSoon() },
                ])
        } else {
            status.showMessage(
                error.message,
                t("Weitere Hinweise stehen in den Protokollen.", "The logs have more details."),
                details: error.details,
                buttons: [
                    StatusWindow.Button(title: t("Erneut versuchen", "Try Again")) { self.start() },
                    StatusWindow.Button(title: t("Protokolle anzeigen", "Show Logs")) { self.showLogs(nil) },
                    StatusWindow.Button(title: t("Beenden", "Quit")) { self.quitSoon() },
                ])
        }
        if SelfTest.isActive {
            quitSoon()
        }
    }

    /// An error before anything was started.
    private func showFatal(_ error: LauncherError) {
        logInfo("\(error.message)\n\(error.details)")
        SelfTest.report("error \(error.message)")
        state = .failed
        stopFinished = true
        status.showMessage(error.message, details: error.details, buttons: [
            StatusWindow.Button(title: t("Beenden", "Quit")) { self.quitSoon() },
        ])
        if SelfTest.isActive {
            quitSoon()
        }
    }

    /// The database or the server ended on its own.
    @objc private func processEnded(_ notification: Notification) {
        guard state == .running || state == .busy else { return }
        state = .failed
        let message = notification.userInfo?["message"] as? String
            ?? t("Potion Zeitgeist wurde unerwartet beendet.", "Potion Zeitgeist stopped unexpectedly.")
        SelfTest.report("error \(message)")
        status.showMessage(
            message,
            t("Weitere Hinweise stehen in den Protokollen.", "The logs have more details."),
            buttons: [
                StatusWindow.Button(title: t("Neu starten", "Restart")) {
                    self.start(skipBackup: true, stopFirst: true)
                },
                StatusWindow.Button(title: t("Protokolle anzeigen", "Show Logs")) { self.showLogs(nil) },
                StatusWindow.Button(title: t("Beenden", "Quit")) { self.quitSoon() },
            ])
        if SelfTest.isActive {
            quitSoon()
        }
    }

    private func launcherError(_ error: Error) -> LauncherError {
        if let error = error as? LauncherError { return error }
        return LauncherError(
            message: t("Ein unerwarteter Fehler ist aufgetreten.", "An unexpected error occurred."),
            details: error.localizedDescription)
    }

    // MARK: Backups

    @objc func createBackup(_ sender: Any?) {
        guard state == .running else { return }
        state = .busy
        status.showProgress(t("Datensicherung wird erstellt …", "Creating a backup …"))
        let engine = self.engine
        queue.async {
            let outcome: Result<URL, Error>
            do {
                outcome = .success(try engine.backup())
            } catch {
                outcome = .failure(error)
            }
            onMain { self.backupFinished(outcome) }
        }
    }

    private func backupFinished(_ outcome: Result<URL, Error>) {
        guard state == .busy else { return }
        state = .running
        switch outcome {
        case .success(let folder):
            SelfTest.report("backup \(folder.path)")
            status.showMessage(
                t("Datensicherung erstellt", "Backup created"),
                shownPath(folder),
                buttons: [
                    StatusWindow.Button(title: "OK") { self.status.close() },
                    StatusWindow.Button(title: t("Im Finder zeigen", "Show in Finder")) {
                        self.status.close()
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    },
                ])
        case .failure(let error):
            if error is Cancelled { return }
            let problem = launcherError(error)
            logInfo("Backup failed: \(problem.message)\n\(problem.details)")
            SelfTest.report("error \(problem.message)")
            status.showMessage(problem.message, details: problem.details, buttons: [
                StatusWindow.Button(title: "OK") { self.status.close() },
                StatusWindow.Button(title: t("Protokolle anzeigen", "Show Logs")) { self.showLogs(nil) },
            ])
        }
    }

    /// A folder as the window shows it, with the home folder as ~.
    private func shownPath(_ folder: URL) -> String {
        (folder.path as NSString).abbreviatingWithTildeInPath
    }

    @objc func showBackups(_ sender: Any?) {
        try? FileManager.default.createDirectory(at: paths.backups, withIntermediateDirectories: true)
        NSWorkspace.shared.open(paths.backups)
    }

    @objc func restoreBackup(_ sender: Any?) {
        guard state == .running else { return }
        let panel = NSOpenPanel()
        panel.title = t("Datensicherung wiederherstellen", "Restore Backup")
        panel.message = t("Wählen Sie den Ordner einer Datensicherung.", "Choose the folder of a backup.")
        panel.prompt = t("Auswählen", "Choose")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        try? FileManager.default.createDirectory(at: paths.backups, withIntermediateDirectories: true)
        panel.directoryURL = paths.backups
        NSApp.activate()
        guard panel.runModal() == .OK, let folder = panel.url, state == .running else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = t("Daten durch die Datensicherung ersetzen?", "Replace the data with the backup?")
        alert.informativeText = t(
            "Alle Daten in Potion Zeitgeist werden durch die Datensicherung „\(folder.lastPathComponent)“ ersetzt. Vorher sichert die App die jetzigen Daten in einer neuen Datensicherung.",
            "All data in Potion Zeitgeist is replaced with the backup “\(folder.lastPathComponent)”. First the app saves the current data in a new backup.")
        alert.addButton(withTitle: t("Ersetzen", "Replace"))
        alert.addButton(withTitle: t("Abbrechen", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn, state == .running else { return }
        restore(from: folder)
    }

    private func restore(from folder: URL) {
        state = .busy
        status.showProgress(t("Datensicherung wird wiederhergestellt …", "Restoring the backup …"))
        let engine = self.engine
        queue.async {
            let outcome: Result<URL, Error>
            do {
                outcome = .success(try engine.restoreAndRestart(from: folder))
            } catch {
                outcome = .failure(error)
            }
            let running = engine.serverRunning
            onMain { self.restoreFinished(outcome, running: running) }
        }
    }

    private func restoreFinished(_ outcome: Result<URL, Error>, running: Bool) {
        guard state == .busy else { return }
        state = running ? .running : .failed
        switch outcome {
        case .success(let safety):
            logInfo("Restore finished; the previous data is in \(safety.path)")
            SelfTest.report("safety-backup \(safety.path)")
            SelfTest.report("restored")
            status.showMessage(
                t("Datensicherung wiederhergestellt", "Backup restored"),
                t("Die Daten von vorher sind gesichert in:\n\(shownPath(safety))",
                  "The previous data is saved in:\n\(shownPath(safety))"),
                buttons: [
                    StatusWindow.Button(title: t("Im Browser öffnen", "Open in Browser")) {
                        self.status.close()
                        self.openInBrowser(nil)
                    },
                    StatusWindow.Button(title: "OK") { self.status.close() },
                ])
        case .failure(let error):
            if error is Cancelled { return }
            let problem = launcherError(error)
            logInfo("Restore failed: \(problem.message)\n\(problem.details)")
            SelfTest.report("error \(problem.message)")
            var buttons = [
                StatusWindow.Button(title: "OK") { self.status.close() },
                StatusWindow.Button(title: t("Protokolle anzeigen", "Show Logs")) { self.showLogs(nil) },
            ]
            if !running {
                buttons = [
                    StatusWindow.Button(title: t("Neu starten", "Restart")) {
                        self.start(skipBackup: true, stopFirst: true)
                    },
                    StatusWindow.Button(title: t("Protokolle anzeigen", "Show Logs")) { self.showLogs(nil) },
                    StatusWindow.Button(title: t("Beenden", "Quit")) { self.quitSoon() },
                ]
            }
            status.showMessage(problem.message, details: problem.details, buttons: buttons)
        }
    }

    /// The weekly backup while the app keeps running for days.
    @objc private func hourly(_ timer: Timer) {
        guard state == .running else { return }
        let engine = self.engine
        queue.async {
            do {
                if let folder = try engine.backupIfDue() {
                    logInfo("Weekly backup created: \(folder.path)")
                }
            } catch {
                logInfo("Weekly backup failed: \(error)")
            }
        }
    }

    /// PZ_SELFTEST_ACTION, once the app runs for the first time.
    private func runSelfTestAction() {
        guard let action = SelfTest.action, !selfTestActionDone else { return }
        selfTestActionDone = true
        if action == "backup" {
            createBackup(nil)
        } else if action.hasPrefix("restore:") {
            restore(from: URL(fileURLWithPath: String(action.dropFirst("restore:".count)), isDirectory: true))
        } else {
            SelfTest.report("error unknown action \(action)")
        }
    }

    // MARK: Menus

    @objc func openInBrowser(_ sender: Any?) {
        guard state == .running, let address = URL(string: url) else { return }
        if SelfTest.isActive {
            SelfTest.report("open \(address.absoluteString)")
            return
        }
        NSWorkspace.shared.open(address)
    }

    @objc func showLogs(_ sender: Any?) {
        NSWorkspace.shared.open(paths.logs)
    }

    @objc func openHelp(_ sender: Any?) {
        if let address = URL(string: AppDelegate.helpURL) {
            NSWorkspace.shared.open(address)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(openInBrowser(_:)), #selector(createBackup(_:)), #selector(restoreBackup(_:)):
            return state == .running
        default:
            return true
        }
    }

    private func buildMenus() {
        let main = NSMenu()

        let appMenu = NSMenu(title: "Potion Zeitgeist")
        appMenu.addItem(
            withTitle: t("Über Potion Zeitgeist", "About Potion Zeitgeist"),
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(item(t("Im Browser öffnen", "Open in Browser"), #selector(openInBrowser(_:)), key: "o"))
        appMenu.addItem(.separator())
        appMenu.addItem(item(t("Datensicherung erstellen", "Create Backup"), #selector(createBackup(_:))))
        appMenu.addItem(item(t("Datensicherungen anzeigen", "Show Backups"), #selector(showBackups(_:))))
        appMenu.addItem(item(t("Datensicherung wiederherstellen …", "Restore Backup …"), #selector(restoreBackup(_:))))
        appMenu.addItem(.separator())
        appMenu.addItem(item(t("Protokolle anzeigen", "Show Logs"), #selector(showLogs(_:))))
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: t("Potion Zeitgeist ausblenden", "Hide Potion Zeitgeist"),
            action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(
            title: t("Andere ausblenden", "Hide Others"),
            action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(
            withTitle: t("Alle einblenden", "Show All"),
            action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: t("Potion Zeitgeist beenden", "Quit Potion Zeitgeist"),
            action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenuItem(appMenu))

        // Copying the details of an error.
        let editMenu = NSMenu(title: t("Bearbeiten", "Edit"))
        editMenu.addItem(withTitle: t("Kopieren", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(
            withTitle: t("Alles auswählen", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(submenuItem(editMenu))

        let windowMenu = NSMenu(title: t("Fenster", "Window"))
        windowMenu.addItem(
            withTitle: t("Im Dock ablegen", "Minimize"),
            action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(
            withTitle: t("Schließen", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(submenuItem(windowMenu))

        let helpMenu = NSMenu(title: t("Hilfe", "Help"))
        helpMenu.addItem(item(t("Anleitung und neue Versionen", "Guide and New Versions"), #selector(openHelp(_:))))
        main.addItem(submenuItem(helpMenu))

        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
        NSApp.helpMenu = helpMenu
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func submenuItem(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    // MARK: Logs

    /// Starts the launcher's log; logs over 5 MB are moved to "<name>.1".
    private func prepareLogs() {
        let manager = FileManager.default
        try? manager.createDirectory(at: paths.logs, withIntermediateDirectories: true)
        for name in ["launcher.log", "server.log", "postgres.log", "backup.log"] {
            let file = paths.logs.appendingPathComponent(name)
            let attributes = try? manager.attributesOfItem(atPath: file.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            if size > 5_000_000 {
                let old = paths.logs.appendingPathComponent(name + ".1")
                try? manager.removeItem(at: old)
                try? manager.moveItem(at: file, to: old)
            }
        }
        Log.shared.use(paths.logs.appendingPathComponent("launcher.log"))
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private var architecture: String {
        #if arch(arm64)
            return "Apple silicon"
        #else
            return "Intel"
        #endif
    }
}
