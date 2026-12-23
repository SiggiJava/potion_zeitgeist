import AppKit
import Darwin

// MARK: - Texts

/// True on a Mac set to German. PZ_LANG=de or PZ_LANG=en overrides it.
let isGerman: Bool = {
    if let forced = nonEmptyEnvironment("PZ_LANG") {
        return forced.hasPrefix("de")
    }
    return (Locale.preferredLanguages.first ?? "en").hasPrefix("de")
}()

/// The German or the English text, matching the Mac's language.
func t(_ german: String, _ english: String) -> String {
    isGerman ? german : english
}

// MARK: - Errors

/// A failure to show to the person: what went wrong, and details (log lines).
struct LauncherError: Error {
    var message: String
    var details: String = ""
    /// The backup before the start failed; the app can start without it.
    var backupFailed = false
}

/// The app is quitting; the step that was running was given up.
struct Cancelled: Error {}

/// Exit status and output of a finished command.
struct CommandResult {
    let status: Int32
    let output: String

    var succeeded: Bool { status == 0 }
}

// MARK: - Environment

func nonEmptyEnvironment(_ name: String) -> String? {
    guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else { return nil }
    return value
}

/// The CI mode, switched on with PZ_SELFTEST=<file>: no browser and no
/// dialogs; progress and results are appended to that file, one per line
/// ("ready <url>", "backup <folder>", "error <message>", "stopped", ...).
enum SelfTest {
    static let statusFile: String? = nonEmptyEnvironment("PZ_SELFTEST")
    /// Done once the app runs: "backup" or "restore:<folder>".
    static let action: String? = nonEmptyEnvironment("PZ_SELFTEST_ACTION")
    /// Where the window saves a picture of each thing it shows.
    static let snapshotFolder: String? = nonEmptyEnvironment("PZ_SELFTEST_SNAPSHOTS")
    private static let lock = NSLock()

    static var isActive: Bool { statusFile != nil }

    static func report(_ line: String) {
        guard let statusFile else { return }
        lock.lock()
        defer { lock.unlock() }
        appendLine(line, to: statusFile)
    }
}

// MARK: - Files

/// Appends a line to a file, creating it when missing. Other programs may
/// write to the same file.
func appendLine(_ line: String, to path: String) {
    let descriptor = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
    guard descriptor >= 0 else { return }
    defer { Darwin.close(descriptor) }
    let text = line.hasSuffix("\n") ? line : line + "\n"
    text.withCString { pointer in
        _ = Darwin.write(descriptor, pointer, strlen(pointer))
    }
}

/// A handle that appends to a log file (for the output of a program).
func appendingHandle(_ url: URL) -> FileHandle {
    let descriptor = Darwin.open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
    guard descriptor >= 0 else { return FileHandle.nullDevice }
    return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
}

/// The last lines of a text.
func lastLines(_ text: String, _ count: Int) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false).suffix(count).joined(separator: "\n")
}

/// The last lines of a (log) file.
func tailOfFile(_ url: URL, lines: Int = 30) -> String {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    try? handle.seek(toOffset: size > 64_000 ? size - 64_000 : 0)
    let data = (try? handle.readToEnd()) ?? Data()
    return lastLines(String(decoding: data, as: UTF8.self), lines)
}

/// The path with all symbolic links resolved (/var becomes /private/var),
/// the way macOS reports the paths of running programs.
func realPath(_ path: String) -> String {
    guard let resolved = Darwin.realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// The KEY=value lines of a secrets.env file, read the way
/// config/runtime.exs reads them (comments and empty values left out).
func parseKeys(_ text: String) -> [String: String] {
    var keys: [String: String] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
        let entry = line.trimmingCharacters(in: .whitespaces)
        guard !entry.hasPrefix("#"), let equals = entry.firstIndex(of: "=") else { continue }
        let name = entry[..<equals].trimmingCharacters(in: .whitespaces)
        let value = entry[entry.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        if !value.isEmpty { keys[name] = value }
    }
    return keys
}

/// Runs `body` on the main thread, also while a file dialog is open or the
/// app waits for its programs to stop before it quits. (Blocks sent with
/// DispatchQueue.main wait until such a wait ends when it began inside
/// another block on that queue.)
func onMainThread(_ body: @escaping @Sendable () -> Void) {
    RunLoop.main.perform(inModes: [.common, .modalPanel]) {
        body()
    }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

/// Base64 of `count` random bytes, like the keys of the Docker image.
func randomBase64(_ count: Int) -> String {
    var bytes = [UInt8](repeating: 0, count: count)
    arc4random_buf(&bytes, count)
    return Data(bytes).base64EncodedString()
}

/// Names backup folders: "2026-12-23_160105", local time, sortable.
let stampFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd_HHmmss"
    return formatter
}()

// MARK: - Log

/// The launcher's own log (launcher.log); in self-test mode also on stderr.
final class Log: @unchecked Sendable {
    static let shared = Log()

    private let lock = NSLock()
    private var path: String?
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    func use(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        path = url.path
    }

    func add(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "\(formatter.string(from: Date())) \(message)"
        if let path {
            appendLine(line, to: path)
        }
        if SelfTest.isActive {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
    }
}

func logInfo(_ message: String) {
    Log.shared.add(message)
}

// MARK: - Paths

/// Where the launcher keeps its files. PZ_HOME, PZ_LOG_DIR, PZ_BACKUP_DIR
/// and PZ_SOCKET_DIR replace the defaults (the tests in CI use them).
struct Paths {
    /// The app's data: database, keys, the runtime copied out of the app.
    let home: URL
    let logs: URL
    let backups: URL
    let runtimes: URL
    let database: URL
    let secrets: URL
    /// Lock file, process IDs, temporary files.
    let run: URL
    /// Folder of the database's Unix socket. Socket paths must stay under
    /// 104 bytes, so it is in the short temporary folder of the user.
    let socketDir: URL
    /// The runtime inside the app bundle.
    let bundledRuntime: URL

    static func standard() -> Paths {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        func folder(_ variable: String, _ fallback: URL) -> URL {
            if let value = nonEmptyEnvironment(variable) {
                return URL(fileURLWithPath: value, isDirectory: true)
            }
            return fallback
        }
        let home = folder("PZ_HOME", library.appendingPathComponent("Application Support/Potion Zeitgeist", isDirectory: true))
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        return Paths(
            home: home,
            logs: folder("PZ_LOG_DIR", library.appendingPathComponent("Logs/Potion Zeitgeist", isDirectory: true)),
            backups: folder("PZ_BACKUP_DIR", home.appendingPathComponent("Backups", isDirectory: true)),
            runtimes: home.appendingPathComponent("runtime", isDirectory: true),
            database: home.appendingPathComponent("postgres", isDirectory: true),
            secrets: home.appendingPathComponent("secrets.env"),
            run: home.appendingPathComponent("run", isDirectory: true),
            socketDir: folder("PZ_SOCKET_DIR", temporary.appendingPathComponent("potion-zeitgeist", isDirectory: true)),
            bundledRuntime: resources.appendingPathComponent("runtime", isDirectory: true)
        )
    }
}

// MARK: - Programs and ports on this Mac

/// True while a process with this ID exists.
func processExists(_ pid: pid_t) -> Bool {
    pid > 0 && (Darwin.kill(pid, 0) == 0 || errno == EPERM)
}

/// The path of the program a process runs, or nil.
func executablePath(of pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: 4096)
    let size = UInt32(buffer.count)
    let length = proc_pidpath(pid, &buffer, size)
    return length > 0 ? String(cString: buffer) : nil
}

/// True when some program answers on this port on 127.0.0.1 or ::1; a
/// browser opening http://localhost may use either address.
func somethingListens(onPort port: Int) -> Bool {
    connectsToLoopback(port: port, ipv6: false) || connectsToLoopback(port: port, ipv6: true)
}

private func connectsToLoopback(port: Int, ipv6: Bool) -> Bool {
    let descriptor = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return false }
    defer { Darwin.close(descriptor) }
    return connectSocket(descriptor, port: port, ipv6: ipv6)
}

/// Connects a socket to 127.0.0.1 (or ::1) on this port.
private func connectSocket(_ descriptor: Int32, port: Int, ipv6: Bool) -> Bool {
    if ipv6 {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(UInt16(port).bigEndian)
        address.sin6_addr = in6addr_loopback
        let length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, length) == 0
            }
        }
    }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let length = socklen_t(MemoryLayout<sockaddr_in>.size)
    return withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, length) == 0
        }
    }
}

/// A plain HTTP GET to the app on 127.0.0.1: status code and body, or nil
/// when nothing answers.
func httpGet(port: Int, path: String) -> (status: Int, body: String)? {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { Darwin.close(descriptor) }
    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    let timeoutSize = socklen_t(MemoryLayout<timeval>.size)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, timeoutSize)
    setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, timeoutSize)
    var noSigpipe: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
    guard connectSocket(descriptor, port: port, ipv6: false) else { return nil }

    let request = "GET \(path) HTTP/1.0\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n"
    let sent = request.withCString { Darwin.send(descriptor, $0, strlen($0), 0) }
    guard sent > 0 else { return nil }

    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while response.count < 1_000_000 {
        let received = buffer.withUnsafeMutableBytes { Darwin.recv(descriptor, $0.baseAddress, $0.count, 0) }
        if received <= 0 { break }
        response.append(contentsOf: buffer[0..<received])
    }
    let text = String(decoding: response, as: UTF8.self)
    let statusLine = text.prefix(while: { $0 != "\r" && $0 != "\n" })
    let parts = statusLine.split(separator: " ")
    guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
    let body = text.range(of: "\r\n\r\n").map { String(text[$0.upperBound...]) } ?? ""
    return (status, body)
}
