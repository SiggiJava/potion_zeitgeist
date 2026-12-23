import AppKit
import Darwin

extension Notification.Name {
    /// Posted on the main queue when the database or the server ended on
    /// its own while the app was running (userInfo["message"]).
    static let engineProcessEnded = Notification.Name("PotionZeitgeistEngineProcessEnded")
}

/// What a start did.
struct StartResult {
    let url: String
    /// A backup made before the start (weekly, or before an update).
    let backup: URL?
    let freshInstall: Bool
}

/// Runs the app on this Mac: copies the runtime out of the app bundle,
/// starts PostgreSQL and the Phoenix server, makes and restores backups,
/// stops everything again.
///
/// The methods block. The launcher calls them one after another on a
/// background queue; only `stopAll` may run at the same time as another
/// method (it cancels a start).
final class Engine: @unchecked Sendable {
    static let databaseName = "potion_zeitgeist"
    static let defaultPort = 4747

    let paths: Paths
    private(set) var port = Engine.defaultPort
    private(set) var buildID = ""
    private var runtime: URL?

    private let lock = NSLock()
    private var stopping = false
    private var monitoring = false
    private var database: Process?
    private var server: Process?
    private var task: Process?
    private var lockDescriptor: Int32 = -1

    init(paths: Paths) {
        self.paths = paths
    }

    var url: String { "http://localhost:\(port)/" }

    // MARK: Start

    /// Everything from the runtime to a server that answers. After a
    /// failure nothing keeps running, so the start can simply be repeated.
    func start(skipBackup: Bool, progress: @escaping (String) -> Void) throws -> StartResult {
        locked {
            stopping = false
            monitoring = false
        }
        do {
            return try startSteps(skipBackup: skipBackup, progress: progress)
        } catch {
            if !(error is Cancelled) {
                stopServer()
                stopDatabase()
            }
            throw error
        }
    }

    private func startSteps(skipBackup: Bool, progress: @escaping (String) -> Void) throws -> StartResult {
        try prepareFolders()
        try prepareRuntime()
        stopLeftovers()
        try ensureSecrets()
        try choosePort()
        let fresh = try startDatabase(progress: progress)
        if !fresh {
            try recoverInterruptedRestore()
        }

        var backupFolder: URL?
        if !fresh, !skipBackup, try databaseExists() {
            do {
                if let previous = lastStartedBuild(), previous != buildID {
                    progress(t("Datensicherung vor dem Update …", "Backing up before the update …"))
                    backupFolder = try backup(suffix: "before-update")
                } else if backupDue() {
                    progress(t("Wöchentliche Datensicherung …", "Weekly backup …"))
                    backupFolder = try backup()
                }
            } catch var error as LauncherError {
                error.backupFailed = true
                throw error
            }
        }

        progress(t("Datenbank wird geprüft …", "Checking the database …"))
        try runSetup()
        progress(t("Potion Zeitgeist wird gestartet …", "Starting Potion Zeitgeist …"))
        try startServer()
        try? "\(buildID)\n".write(to: paths.home.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        removeOtherRuntimes()
        locked { monitoring = true }
        return StartResult(url: url, backup: backupFolder, freshInstall: fresh)
    }

    /// Creates the folders the launcher writes to.
    func prepareFolders() throws {
        let manager = FileManager.default
        for folder in [paths.home, paths.run, paths.logs] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        _ = chmod(paths.home.path, 0o700)
        // Settings files the release writes on every start.
        try? manager.removeItem(at: releaseTemporary)
        try manager.createDirectory(at: releaseTemporary, withIntermediateDirectories: true)
        try makePrivateFolder(paths.socketDir)
        let socket = paths.socketDir.path + "/.s.PGSQL.5432"
        if socket.utf8.count > 103 {
            throw LauncherError(
                message: t("Der Pfad für die Datenbank ist zu lang.", "The path for the database is too long."),
                details: socket)
        }
    }

    /// A folder only this user may enter, also when it already existed.
    private func makePrivateFolder(_ url: URL) throws {
        let path = url.path
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            throw LauncherError(
                message: t("Der Ordner \(path) kann nicht angelegt werden.", "Cannot create the folder \(path)."),
                details: String(cString: strerror(errno)))
        }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw LauncherError(
                message: t("Der Ordner \(path) gehört einem anderen Benutzer.", "The folder \(path) belongs to another user."))
        }
        _ = chmod(path, 0o700)
    }

    /// False when another copy of the app already runs with the same data.
    func lockInstance() -> Bool {
        let path = paths.run.appendingPathComponent("launcher.lock").path
        let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return true }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            Darwin.close(descriptor)
            return false
        }
        lockDescriptor = descriptor
        return true
    }

    /// Copies the runtime out of the app bundle into the data folder, once
    /// per build, and runs the programs from there: a downloaded app carries
    /// a quarantine flag on every file, and macOS may run it from a hidden
    /// read-only place (App Translocation). The copy has neither.
    func prepareRuntime() throws {
        let manager = FileManager.default
        let idFile = paths.bundledRuntime.appendingPathComponent("build-id")
        guard let id = try? String(contentsOf: idFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty, !id.contains("/") else {
            throw LauncherError(
                message: t("Die App ist unvollständig. Bitte laden Sie sie neu herunter.",
                           "The app is incomplete. Please download it again."),
                details: idFile.path)
        }
        let target = paths.runtimes.appendingPathComponent(id, isDirectory: true)
        if !manager.fileExists(atPath: target.appendingPathComponent(".complete").path) {
            logInfo("Copying the runtime \(id) out of the app")
            try manager.createDirectory(at: paths.runtimes, withIntermediateDirectories: true)
            let incoming = paths.runtimes.appendingPathComponent(".incoming", isDirectory: true)
            try? manager.removeItem(at: incoming)
            let result = try runTask(
                "/usr/bin/ditto",
                ["--norsrc", "--noextattr", "--noacl", "--noqtn", paths.bundledRuntime.path, incoming.path],
                timeout: 900)
            guard result.succeeded else {
                throw LauncherError(
                    message: t("Die App konnte nicht eingerichtet werden.", "The app could not be set up."),
                    details: lastLines(result.output, 20))
            }
            manager.createFile(atPath: incoming.appendingPathComponent(".complete").path, contents: Data())
            try? manager.removeItem(at: target)
            try manager.moveItem(at: incoming, to: target)
            SelfTest.report("runtime-copied \(id)")
        }
        buildID = id
        runtime = target
    }

    /// Deletes the runtimes of earlier builds (once this one started fine).
    private func removeOtherRuntimes() {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: paths.runtimes.path) else { return }
        for name in names where name != buildID {
            try? manager.removeItem(at: paths.runtimes.appendingPathComponent(name))
            logInfo("Removed the runtime \(name)")
        }
    }

    /// Stops programs of an earlier run that still run because the launcher
    /// was force-quit or crashed.
    func stopLeftovers() {
        let manager = FileManager.default
        let runtimeRoot = realPath(paths.runtimes.path) + "/"
        func ours(_ pid: pid_t) -> Bool {
            guard processExists(pid), let path = executablePath(of: pid) else { return false }
            return path.hasPrefix(runtimeRoot)
        }

        for name in ["server.pid", "task.pid"] {
            let file = paths.run.appendingPathComponent(name)
            if let pid = readPid(file), ours(pid) {
                logInfo("Stopping the leftover program \(pid) (\(name))")
                stopPid(pid, signal: SIGTERM, then: SIGKILL, wait: 20)
            }
            try? manager.removeItem(at: file)
        }

        let postmasterPid = paths.database.appendingPathComponent("postmaster.pid")
        if let pid = readPid(postmasterPid), processExists(pid) {
            if ours(pid) {
                logInfo("Stopping the leftover database server \(pid)")
                stopPid(pid, signal: SIGINT, then: SIGQUIT, wait: 60)
            } else if let path = executablePath(of: pid), !path.hasSuffix("/postgres") {
                // A lock file left by a crash whose process ID now belongs to
                // another program: PostgreSQL would refuse to start.
                logInfo("Removing a stale postmaster.pid (process \(pid) is \(path))")
                try? manager.removeItem(at: postmasterPid)
            }
        }
    }

    private func readPid(_ file: URL) -> pid_t? {
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let first = text.split(whereSeparator: \.isNewline).first,
              let pid = pid_t(first.trimmingCharacters(in: .whitespaces)), pid > 0 else { return nil }
        return pid
    }

    private func writePid(_ pid: pid_t, _ name: String) {
        try? "\(pid)\n".write(to: paths.run.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    /// Sends `signal` to a process that is not a child of the launcher,
    /// waits, then sends `fallback`, and finally SIGKILL.
    private func stopPid(_ pid: pid_t, signal: Int32, then fallback: Int32, wait seconds: Double) {
        _ = Darwin.kill(pid, signal)
        if waitForPidExit(pid, seconds) { return }
        _ = Darwin.kill(pid, fallback)
        if waitForPidExit(pid, 10) { return }
        _ = Darwin.kill(pid, SIGKILL)
        _ = waitForPidExit(pid, 5)
    }

    private func waitForPidExit(_ pid: pid_t, _ seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if Darwin.kill(pid, 0) != 0 && errno == ESRCH { return true }
            usleep(100_000)
        } while Date() < deadline
        return false
    }

    /// Generates the keys that are missing in secrets.env (same format as
    /// the Docker image): SECRET_KEY_BASE signs cookies, VAULT_KEY encrypts
    /// names and e-mail addresses in the database.
    func ensureSecrets() throws {
        var content = (try? String(contentsOf: paths.secrets, encoding: .utf8)) ?? ""
        let present = parseKeys(content)

        var generated: [String] = []
        for (name, bytes) in [("SECRET_KEY_BASE", 64), ("VAULT_KEY", 32)] where present[name] == nil {
            if content.isEmpty {
                content = """
                # Potion Zeitgeist keys. Keep a copy of this file in a safe place.
                # VAULT_KEY decrypts the names and e-mail addresses in the database:
                # without it they cannot be read. The app reads this file on every start.

                """
            } else if !content.hasSuffix("\n") {
                content += "\n"
            }
            content += "\(name)=\(randomBase64(bytes))\n"
            generated.append(name)
        }
        guard !generated.isEmpty else { return }
        try writeSecrets(content)
        logInfo("New keys generated: \(generated.joined(separator: ", ")) (\(paths.secrets.path))")
        SelfTest.report("keys-generated \(generated.joined(separator: " "))")
    }

    private func writeSecrets(_ text: String) throws {
        let manager = FileManager.default
        let temporary = paths.secrets.appendingPathExtension("new")
        try? manager.removeItem(at: temporary)
        guard manager.createFile(atPath: temporary.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]),
              Darwin.rename(temporary.path, paths.secrets.path) == 0 else {
            throw LauncherError(
                message: t("Die Schlüsseldatei konnte nicht geschrieben werden.", "The key file could not be written."),
                details: paths.secrets.path)
        }
    }

    /// The port of the last start, or the next free one when another program
    /// uses it now (remembered for the next start).
    func choosePort() throws {
        let file = paths.home.appendingPathComponent("port")
        let saved = (try? String(contentsOf: file, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        var candidate = saved ?? Engine.defaultPort
        var attempts = 0
        while somethingListens(onPort: candidate) {
            attempts += 1
            if attempts >= 100 {
                throw LauncherError(
                    message: t("Für Potion Zeitgeist wurde kein freier Port gefunden.", "No free port was found for Potion Zeitgeist."))
            }
            candidate = candidate >= 65_000 ? Engine.defaultPort : candidate + 1
        }
        if let saved, saved != candidate {
            logInfo("Port \(saved) is used by another program; using \(candidate)")
        }
        port = candidate
        try? "\(candidate)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    // MARK: Database

    private var pgBin: URL {
        runtime!.appendingPathComponent("pgsql/bin", isDirectory: true)
    }

    private var postgresLog: URL { paths.logs.appendingPathComponent("postgres.log") }
    private var serverLog: URL { paths.logs.appendingPathComponent("server.log") }
    private var backupLog: URL { paths.logs.appendingPathComponent("backup.log") }
    private var socketArgument: String { "--host=\(paths.socketDir.path)" }

    /// Starts PostgreSQL. On a new installation the database files are
    /// created first; returns true then.
    func startDatabase(progress: (String) -> Void) throws -> Bool {
        let manager = FileManager.default
        var created = false
        let versionFile = paths.database.appendingPathComponent("PG_VERSION")
        if manager.fileExists(atPath: versionFile.path) {
            let version = (try? String(contentsOf: versionFile, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
            guard version == "16" else {
                throw LauncherError(
                    message: t("Die Datenbank wurde mit PostgreSQL \(version) angelegt, diese App enthält PostgreSQL 16.",
                               "The database was created with PostgreSQL \(version); this app contains PostgreSQL 16."),
                    details: paths.database.path)
            }
        } else {
            if manager.fileExists(atPath: paths.database.path) {
                // Not made by this launcher (it creates the files elsewhere
                // and renames them): kept aside, never deleted.
                let aside = paths.home.appendingPathComponent("postgres-incomplete-\(stampFormatter.string(from: Date()))")
                try manager.moveItem(at: paths.database, to: aside)
            }
            progress(t("Datenbank wird eingerichtet …", "Setting up the database …"))
            let incoming = paths.home.appendingPathComponent("postgres.new", isDirectory: true)
            try? manager.removeItem(at: incoming)
            let result = try runTask(pgBin.appendingPathComponent("initdb").path, [
                "--pgdata=\(incoming.path)",
                "--username=postgres",
                // Only this user can reach the socket (see prepareFolders).
                "--auth-local=trust",
                "--auth-host=reject",
                "--encoding=UTF8",
                "--locale=en_US.UTF-8",
                // Sorting by bytes does not change with macOS updates.
                "--lc-collate=C",
                "--lc-messages=C",
                "--data-checksums",
                "--no-instructions",
            ], log: postgresLog, timeout: 600)
            guard result.succeeded else {
                throw LauncherError(
                    message: t("Die Datenbank konnte nicht eingerichtet werden.", "The database could not be set up."),
                    details: lastLines(result.output, 30))
            }
            try manager.moveItem(at: incoming, to: paths.database)
            created = true
        }

        progress(t("Datenbank wird gestartet …", "Starting the database …"))
        let process = Process()
        process.executableURL = pgBin.appendingPathComponent("postgres")
        process.arguments = [
            "-D", paths.database.path,
            // Only the Unix socket in a private folder, no network port.
            "-c", "listen_addresses=",
            "-c", "unix_socket_directories=\(paths.socketDir.path)",
            "-c", "unix_socket_permissions=0700",
            // One person on one Mac: few connections and helpers.
            "-c", "max_connections=20",
            "-c", "max_worker_processes=4",
            "-c", "wal_level=minimal",
            "-c", "max_wal_senders=0",
            // Really on disk at every commit, also on a Mac (F_FULLFSYNC).
            "-c", "wal_sync_method=fsync_writethrough",
        ]
        process.environment = baseEnvironment()
        process.currentDirectoryURL = paths.database
        let output = appendingHandle(postgresLog)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try spawn(process, role: .database)
        try waitForDatabase(process)
        return created
    }

    /// Waits until PostgreSQL marks itself "ready" in postmaster.pid.
    private func waitForDatabase(_ process: Process) throws {
        let pidFile = paths.database.appendingPathComponent("postmaster.pid")
        let ownPid = String(process.processIdentifier)
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            try checkNotStopping()
            guard process.isRunning else {
                throw LauncherError(
                    message: t("Die Datenbank ließ sich nicht starten.", "The database did not start."),
                    details: tailOfFile(postgresLog))
            }
            if let text = try? String(contentsOf: pidFile, encoding: .utf8) {
                let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                if lines.count > 7 && lines[0] == ownPid && lines[7] == "ready" { return }
            }
            usleep(100_000)
        }
        throw LauncherError(
            message: t("Die Datenbank hat nicht rechtzeitig geantwortet.", "The database did not answer in time."),
            details: tailOfFile(postgresLog))
    }

    /// True when the app's database exists (it does not before the first
    /// setup has run).
    func databaseExists() throws -> Bool {
        let output = try psql([
            "--dbname=postgres", "--tuples-only", "--no-align",
            "--command=SELECT 1 FROM pg_database WHERE datname = '\(Engine.databaseName)'",
        ])
        return output.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    /// Puts the data back in place when the app was stopped in the moment a
    /// restore swapped the databases, and removes what a restore left.
    private func recoverInterruptedRestore() throws {
        let name = Engine.databaseName
        let output = try psql([
            "--dbname=postgres", "--tuples-only", "--no-align",
            "--command=SELECT datname FROM pg_database WHERE datname IN ('\(name)', '\(name)_old', '\(name)_restore')",
        ])
        let present = Set(output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
        var commands: [String] = []
        if present.contains(name + "_old") {
            if present.contains(name) {
                commands.append("DROP DATABASE \(name)_old WITH (FORCE)")
            } else {
                logInfo("Putting back the data of an interrupted restore")
                commands.append("ALTER DATABASE \(name)_old RENAME TO \(name)")
            }
        }
        if present.contains(name + "_restore") {
            commands.append("DROP DATABASE \(name)_restore WITH (FORCE)")
        }
        if !commands.isEmpty {
            try psql(["--dbname=postgres"] + commands.map { "--command=\($0)" })
        }
    }

    /// Runs psql as the database owner; returns its output.
    @discardableResult
    private func psql(_ arguments: [String]) throws -> String {
        let result = try runTask(
            pgBin.appendingPathComponent("psql").path,
            [socketArgument, "--username=postgres", "--no-psqlrc", "--set=ON_ERROR_STOP=1"] + arguments,
            timeout: 600)
        guard result.succeeded else {
            throw LauncherError(
                message: t("Ein Befehl an die Datenbank ist fehlgeschlagen.", "A database command failed."),
                details: lastLines(result.output, 20))
        }
        return result.output
    }

    // MARK: Server

    private var releaseCommand: String {
        runtime!.appendingPathComponent("release/bin/potion_zeitgeist").path
    }

    private var releaseTemporary: URL {
        paths.run.appendingPathComponent("release-tmp", isDirectory: true)
    }

    /// Runs an Elixir expression in the app (`bin/potion_zeitgeist eval`).
    private func runRelease(_ expression: String, environment: [String: String]) throws -> CommandResult {
        try runTask(releaseCommand, ["eval", expression], environment: environment, log: serverLog, timeout: 1800)
    }

    /// Settings of the app (config/runtime.exs) for this Mac. `database` and
    /// `keys` replace the app's database and the keys in secrets.env (to
    /// check a restored backup before it replaces the data).
    private func appEnvironment(database: String = Engine.databaseName, keys: [String: String] = [:]) -> [String: String] {
        var environment = baseEnvironment()
        for name in ["SECRET_KEY_BASE", "VAULT_KEY"] {
            if let value = keys[name] { environment[name] = value }
        }
        environment["RELEASE_DISTRIBUTION"] = "none"
        environment["RELEASE_TMP"] = releaseTemporary.path
        environment["ERL_CRASH_DUMP"] = paths.logs.appendingPathComponent("erl_crash.dump").path
        environment["PHX_SERVER"] = "true"
        environment["PHX_HOST"] = "localhost"
        environment["PORT"] = String(port)
        environment["BIND_IP"] = "127.0.0.1"
        environment["FORCE_SSL"] = "false"
        environment["DATA_DIR"] = paths.home.path
        environment["DATABASE_URL"] = "ecto://postgres@localhost/\(database)"
        environment["DATABASE_SOCKET_DIR"] = paths.socketDir.path
        environment["POOL_SIZE"] = "5"
        return environment
    }

    private func baseEnvironment() -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        for name in ["HOME", "USER", "LOGNAME", "TMPDIR", "SHELL"] {
            if let value = inherited[name] { environment[name] = value }
        }
        return environment
    }

    /// Creates the app's database when needed, checks the keys against the
    /// stored data and runs migrations (PotionZeitgeist.Release).
    func runSetup() throws {
        let result = try runRelease(
            "PotionZeitgeist.Release.create_database(); PotionZeitgeist.Release.setup()",
            environment: appEnvironment())
        guard result.succeeded else {
            if result.output.contains("VAULT_KEY does not match") {
                throw LauncherError(
                    message: t("Die Schlüssel in secrets.env passen nicht zu den gespeicherten Daten. Stellen Sie die secrets.env aus Ihrer letzten Datensicherung wieder her.",
                               "The keys in secrets.env do not match the stored data. Put back the secrets.env from your latest backup."),
                    details: paths.secrets.path)
            }
            throw LauncherError(
                message: t("Die Datenbank konnte nicht vorbereitet werden.", "The database could not be prepared."),
                details: lastLines(result.output, 30))
        }
    }

    /// Starts the Phoenix server and waits until /health answers.
    func startServer() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: releaseCommand)
        process.arguments = ["start"]
        process.environment = appEnvironment()
        process.currentDirectoryURL = paths.run
        let output = appendingHandle(serverLog)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try spawn(process, role: .server)
        writePid(process.processIdentifier, "server.pid")

        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            try checkNotStopping()
            guard process.isRunning else {
                throw LauncherError(
                    message: t("Potion Zeitgeist ließ sich nicht starten.", "Potion Zeitgeist did not start."),
                    details: tailOfFile(serverLog))
            }
            if let response = httpGet(port: port, path: "/health"), response.status == 200 { return }
            usleep(250_000)
        }
        throw LauncherError(
            message: t("Potion Zeitgeist hat nicht rechtzeitig geantwortet.", "Potion Zeitgeist did not answer in time."),
            details: tailOfFile(serverLog))
    }

    // MARK: Backups

    private let backupReadme = """
    Potion Zeitgeist – Datensicherung / backup

    potion_zeitgeist.dump  Die Datenbank (PostgreSQL 16, pg_dump im Format "custom").
                           The database (PostgreSQL 16, pg_dump custom format).
    secrets.env            Die Schlüssel. VAULT_KEY entschlüsselt die Namen und
                           E-Mail-Adressen in der Datenbank; ohne ihn sind sie
                           nicht lesbar.
                           The keys. VAULT_KEY decrypts the names and e-mail
                           addresses in the database; without it they cannot
                           be read.

    Beide Dateien gehören zusammen. Bewahren Sie sie sicher auf.
    Both files belong together. Keep them in a safe place.

    Wiederherstellen: in Potion Zeitgeist im Menü "Datensicherung
    wiederherstellen …" diesen Ordner wählen.
    Restore: choose this folder with "Restore Backup …" in the menu of
    Potion Zeitgeist.

    """

    /// When the newest backup was made (from the folder names), or nil.
    func newestBackupDate() -> Date? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.backups.path)) ?? []
        return names.compactMap { name -> Date? in
            guard !name.hasPrefix("."), name.count >= 17 else { return nil }
            return stampFormatter.date(from: String(name.prefix(17)))
        }.max()
    }

    /// True when the newest backup is older than a week.
    func backupDue() -> Bool {
        guard let newest = newestBackupDate() else { return true }
        return Date().timeIntervalSince(newest) > 7 * 24 * 3600
    }

    /// The weekly backup while the app keeps running.
    func backupIfDue() throws -> URL? {
        guard locked({ monitoring }), backupDue() else { return nil }
        return try backup()
    }

    /// Saves the database (pg_dump) and the keys into a new folder in the
    /// backup folder and returns it. The folder only appears when complete.
    func backup(suffix: String? = nil) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: paths.backups, withIntermediateDirectories: true)
        var name = stampFormatter.string(from: Date())
        if let suffix { name += "_" + suffix }
        var folder = paths.backups.appendingPathComponent(name, isDirectory: true)
        var number = 2
        while manager.fileExists(atPath: folder.path) {
            folder = paths.backups.appendingPathComponent("\(name)-\(number)", isDirectory: true)
            number += 1
        }

        let incoming = paths.backups.appendingPathComponent(".incomplete-\(folder.lastPathComponent)", isDirectory: true)
        try? manager.removeItem(at: incoming)
        try manager.createDirectory(at: incoming, withIntermediateDirectories: true)
        let result = try runTask(pgBin.appendingPathComponent("pg_dump").path, [
            socketArgument, "--username=postgres", "--format=custom",
            "--file=\(incoming.appendingPathComponent("potion_zeitgeist.dump").path)",
            Engine.databaseName,
        ], log: backupLog, timeout: 3600)
        guard result.succeeded else {
            try? manager.removeItem(at: incoming)
            throw LauncherError(
                message: t("Die Datensicherung ist fehlgeschlagen.", "The backup failed."),
                details: lastLines(result.output, 20))
        }
        try manager.copyItem(at: paths.secrets, to: incoming.appendingPathComponent("secrets.env"))
        try backupReadme.write(to: incoming.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
        try manager.moveItem(at: incoming, to: folder)
        logInfo("Backup created: \(folder.path)")
        return folder
    }

    /// Replaces the app's data with a backup folder: potion_zeitgeist.dump
    /// (or the Docker package's backup.dump) and secrets.env (or
    /// secrets.env.backup). Makes a backup of the current data first and
    /// returns it, then restores into a new database and swaps it in only
    /// when that worked. Leaves the server stopped.
    func restore(from folder: URL) throws -> URL {
        let manager = FileManager.default
        let names = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        guard let dumpName = ["potion_zeitgeist.dump", "backup.dump"].first(where: { names.contains($0) })
                ?? names.first(where: { $0.hasSuffix(".dump") }) else {
            throw LauncherError(
                message: t("In diesem Ordner ist keine Datensicherung (keine .dump-Datei).",
                           "This folder holds no backup (no .dump file)."),
                details: folder.path)
        }
        guard let secretsName = ["secrets.env", "secrets.env.backup"].first(where: { names.contains($0) }),
              let secrets = try? String(contentsOf: folder.appendingPathComponent(secretsName), encoding: .utf8),
              let vaultKey = parseKeys(secrets)["VAULT_KEY"], Data(base64Encoded: vaultKey)?.count == 32 else {
            throw LauncherError(
                message: t("Zu dieser Datensicherung fehlen die Schlüssel (secrets.env mit VAULT_KEY).",
                           "The keys of this backup are missing (secrets.env with VAULT_KEY)."),
                details: folder.path)
        }

        // A copy, read by the helper programs: the folder may be one that
        // only the app itself was given access to (file dialog).
        let dump = paths.run.appendingPathComponent("restore.dump")
        try? manager.removeItem(at: dump)
        try manager.copyItem(at: folder.appendingPathComponent(dumpName), to: dump)
        defer { try? manager.removeItem(at: dump) }
        let restoreTool = pgBin.appendingPathComponent("pg_restore").path
        let listing = try runTask(restoreTool, ["--list", dump.path], timeout: 600)
        guard listing.succeeded else {
            throw LauncherError(
                message: t("Die Datensicherung ist nicht lesbar.", "The backup cannot be read."),
                details: lastLines(listing.output, 20))
        }

        locked { monitoring = false }
        stopServer()
        let safety = try backup(suffix: "before-restore")

        let name = Engine.databaseName
        let incoming = name + "_restore"
        try psql([
            "--dbname=postgres",
            "--command=DROP DATABASE IF EXISTS \(incoming) WITH (FORCE)",
            "--command=CREATE DATABASE \(incoming)",
        ])
        let restored = try runTask(restoreTool, [
            socketArgument, "--username=postgres", "--dbname=\(incoming)",
            "--no-owner", "--no-acl", "--exit-on-error", dump.path,
        ], log: backupLog, timeout: 7200)
        guard restored.succeeded else {
            _ = try? psql(["--dbname=postgres", "--command=DROP DATABASE IF EXISTS \(incoming) WITH (FORCE)"])
            throw LauncherError(
                message: t("Die Datensicherung konnte nicht eingespielt werden. Die bisherigen Daten sind unverändert.",
                           "The backup could not be restored. The data is unchanged."),
                details: lastLines(restored.output, 20))
        }

        // Before anything is replaced, the app checks the backup's keys
        // against the restored data and updates its tables to this version.
        let check = try runRelease(
            "PotionZeitgeist.Release.setup()",
            environment: appEnvironment(database: incoming, keys: parseKeys(secrets)))
        guard check.succeeded else {
            _ = try? psql(["--dbname=postgres", "--command=DROP DATABASE IF EXISTS \(incoming) WITH (FORCE)"])
            if check.output.contains("VAULT_KEY does not match") {
                // The app's own explanation (in server.log) is written for
                // Docker installs, so the window does not show it.
                throw LauncherError(
                    message: t("Die Schlüssel (secrets.env) passen nicht zu dieser Datensicherung. Die bisherigen Daten sind unverändert.",
                               "The keys (secrets.env) do not match this backup. The data is unchanged."))
            }
            throw LauncherError(
                message: t("Die Datensicherung konnte nicht eingespielt werden. Die bisherigen Daten sind unverändert.",
                           "The backup could not be restored. The data is unchanged."),
                details: lastLines(check.output, 30))
        }

        var swap = ["--dbname=postgres", "--command=DROP DATABASE IF EXISTS \(name)_old WITH (FORCE)"]
        if try databaseExists() {
            swap += [
                "--command=SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '\(name)' AND pid <> pg_backend_pid()",
                "--command=ALTER DATABASE \(name) RENAME TO \(name)_old",
            ]
        }
        swap += [
            "--command=ALTER DATABASE \(incoming) RENAME TO \(name)",
            "--command=DROP DATABASE IF EXISTS \(name)_old WITH (FORCE)",
        ]
        try psql(swap)
        try writeSecrets(secrets)
        // A key missing in the backup's file (SECRET_KEY_BASE) is made anew.
        try ensureSecrets()
        logInfo("Restored the backup \(folder.path)")
        return safety
    }

    /// Restores a backup (see `restore`) and starts the server again, also
    /// when the restore failed (then with the unchanged data).
    func restoreAndRestart(from folder: URL) throws -> URL {
        do {
            let safety = try restore(from: folder)
            try runSetup()
            try startServer()
            locked { monitoring = true }
            return safety
        } catch {
            if !(error is Cancelled) && !serverRunning {
                logInfo("Starting the server again after the failed restore")
                do {
                    try runSetup()
                    try startServer()
                    locked { monitoring = true }
                } catch {
                    logInfo("The server did not start again: \(error)")
                }
            }
            throw error
        }
    }

    var serverRunning: Bool {
        locked { server != nil }
    }

    // MARK: Stopping

    /// Stops everything, also a start that is still running.
    func stopAll() {
        let current = locked { () -> Process? in
            stopping = true
            monitoring = false
            return task
        }
        if let current {
            stop(current, signal: SIGTERM, wait: 10, then: SIGKILL)
        }
        stopServer()
        stopDatabase()
    }

    /// Stops the server. On SIGTERM the Erlang VM shuts down cleanly.
    func stopServer() {
        let process: Process? = locked {
            let current = server
            server = nil
            return current
        }
        if let process {
            stop(process, signal: SIGTERM, wait: 30, then: SIGKILL)
        }
        try? FileManager.default.removeItem(at: paths.run.appendingPathComponent("server.pid"))
    }

    /// Stops PostgreSQL. SIGINT is its fast shutdown: ends the connections
    /// and writes everything to disk.
    func stopDatabase() {
        let process: Process? = locked {
            let current = database
            database = nil
            return current
        }
        if let process {
            stop(process, signal: SIGINT, wait: 60, then: SIGQUIT)
        }
    }

    private func stop(_ process: Process, signal: Int32, wait seconds: Double, then fallback: Int32) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        _ = Darwin.kill(pid, signal)
        if waitUntilEnded(process, seconds) { return }
        logInfo("Process \(pid) did not stop in time")
        _ = Darwin.kill(pid, fallback)
        if waitUntilEnded(process, 10) { return }
        _ = Darwin.kill(pid, SIGKILL)
        _ = waitUntilEnded(process, 5)
    }

    private func waitUntilEnded(_ process: Process, _ seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        return !process.isRunning
    }

    // MARK: Processes

    private enum Role {
        case database, server, task
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func checkNotStopping() throws {
        if locked({ stopping }) { throw Cancelled() }
    }

    /// Starts a program and keeps track of it, unless the app is quitting.
    private func spawn(_ process: Process, role: Role, ended: (@Sendable () -> Void)? = nil) throws {
        process.terminationHandler = { [weak self] finished in
            self?.processEnded(finished, role: role)
            ended?()
        }
        try locked {
            if stopping { throw Cancelled() }
            try process.run()
            switch role {
            case .database: database = process
            case .server: server = process
            case .task: task = process
            }
        }
    }

    /// A program ended. The database and the server count as ended
    /// unexpectedly unless stopServer/stopDatabase forgot them first.
    private func processEnded(_ process: Process, role: Role) {
        let unexpected: Bool = locked {
            switch role {
            case .database where database === process:
                database = nil
            case .server where server === process:
                server = nil
            case .task where task === process:
                task = nil
                return false
            default:
                return false
            }
            return monitoring && !stopping
        }
        guard unexpected else { return }
        let message = role == .database
            ? t("Die Datenbank wurde unerwartet beendet.", "The database stopped unexpectedly.")
            : t("Potion Zeitgeist wurde unerwartet beendet.", "Potion Zeitgeist stopped unexpectedly.")
        logInfo("\(message) (exit status \(process.terminationStatus))")
        onMainThread {
            NotificationCenter.default.post(name: .engineProcessEnded, object: nil, userInfo: ["message": message])
        }
    }

    /// Runs a short command and waits for it (at most `timeout` seconds).
    /// Its output is returned and appended to `log`.
    func runTask(_ executable: String, _ arguments: [String], environment: [String: String]? = nil,
                 log: URL? = nil, timeout: TimeInterval) throws -> CommandResult {
        let manager = FileManager.default
        let outputFile = paths.run.appendingPathComponent("task-\(UUID().uuidString).out")
        manager.createFile(atPath: outputFile.path, contents: nil)
        defer { try? manager.removeItem(at: outputFile) }
        let output = try FileHandle(forWritingTo: outputFile)
        defer { try? output.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment ?? baseEnvironment()
        process.currentDirectoryURL = paths.run
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        let finished = DispatchSemaphore(value: 0)
        try spawn(process, role: .task) { finished.signal() }
        writePid(process.processIdentifier, "task.pid")
        defer { try? manager.removeItem(at: paths.run.appendingPathComponent("task.pid")) }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            stop(process, signal: SIGTERM, wait: 10, then: SIGKILL)
            throw LauncherError(
                message: t("Ein Schritt hat zu lange gedauert.", "A step took too long."),
                details: "\(executable) \(arguments.joined(separator: " "))")
        }
        let text = String(decoding: (try? Data(contentsOf: outputFile)) ?? Data(), as: UTF8.self)
        if let log {
            let command = URL(fileURLWithPath: executable).lastPathComponent
            appendLine("$ \(command) \(arguments.joined(separator: " "))\n\(text)", to: log.path)
        }
        try checkNotStopping()
        return CommandResult(status: process.terminationStatus, output: text)
    }

    private func lastStartedBuild() -> String? {
        let text = try? String(contentsOf: paths.home.appendingPathComponent("version"), encoding: .utf8)
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }
}
