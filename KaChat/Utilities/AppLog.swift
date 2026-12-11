import Foundation
import os
import MachO
import MetricKit
import CryptoKit

/// Drop-in replacement for `NSLog` with the same variadic format-string signature, so every
/// existing call site can be migrated by literally renaming `NSLog(` to `AppLog.log(` with no
/// other changes.
///
/// Why this exists: plain `NSLog` calls were not showing up at all in the exported diagnostics
/// archive (`SettingsView.collectAppLogs()` queries `OSLogStore(scope: .currentProcessIdentifier)`)
/// - only system-framework log lines (which all use the structured `Logger`/`os_log` API) came
/// through. Routing our own logging through `Logger` with an explicit subsystem makes it
/// reliably queryable the same way, so future diagnostics exports actually contain the app's own
/// `[Tag] ...` lines instead of being silently empty.
enum AppLog {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.kachat.app",
        category: "app"
    )

    /// A full Kaspa address (`kaspa:`, `kaspatest:`, or the `_` form used in keys and file names).
    private static let addressPattern = try? NSRegularExpression(
        pattern: "\\b(?:kaspa|kaspatest|kaspasim|kaspadev)[:_]([a-z0-9]{12,})", options: [.caseInsensitive]
    )

    /// Every address in a log line is cut to "…" and its last 8 characters, wherever it came from
    /// (a format argument, a URL, a key name), so call sites need no care of their own.
    static func shortenAddresses(_ message: String) -> String {
        guard let addressPattern else { return message }
        let ns = message as NSString
        var out = message
        for match in addressPattern.matches(in: message, range: NSRange(location: 0, length: ns.length)).reversed() {
            let payload = ns.substring(with: match.range(at: 1))
            guard let range = Range(match.range, in: out) else { continue }
            out.replaceSubrange(range, with: "…" + payload.suffix(8))
        }
        return out
    }

    static func log(_ format: String, _ args: CVarArg...) {
        let message = shortenAddresses(String(format: format, arguments: args))
        // The whole message is marked public (not per-argument private, os_log's default) since
        // this mirrors NSLog's own behavior - everything logged here was already visible in
        // Console before, and none of these call sites log secrets (keys/seed phrases/decrypted
        // message content are never passed to NSLog/AppLog anywhere in this codebase).
        logger.log("\(message, privacy: .public)")
        CrashCapture.append(message)
    }
}

/// Keeps what a crash needs for the diagnostics file (owner, 2026-12-09: a crash's file held only the
/// launch after it). iOS lets an app read its own system log for the running process alone, so:
/// - every `AppLog` line also goes to a log file that survives launches (`Diagnostics/log.txt`, rolled to
///   `log.1.txt` at 1.5 MB), written straight through so nothing waits in a buffer when K dies;
/// - a crash signal or an uncaught exception writes its stack to `crash-signal.txt` (picked up into `crashes/` on
///   the next launch), with the binary's UUID and load address so it can be symbolicated;
/// - MetricKit's crash, hang and exception reports, which iOS hands over on a later launch, are saved to `crashes/`.
/// Settings > Advanced > Diagnostics puts all of it in its file (`exportFiles`).
enum CrashCapture {
    private static let logCap: UInt64 = 1_500_000
    private static let keptReports = 20
    private static let lock = NSLock()
    nonisolated(unsafe) private static var started = false
    nonisolated(unsafe) private static var logFD: Int32 = -1
    nonisolated(unsafe) private static var logBytes: UInt64 = 0
    /// Read by the signal handler: set once in `start`, never changed after.
    nonisolated(unsafe) private static var crashFD: Int32 = -1
    nonisolated(unsafe) private static var frames: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
    nonisolated(unsafe) private static var header: UnsafeMutablePointer<UInt8>?
    nonisolated(unsafe) private static var headerLength = 0
    nonisolated(unsafe) private static var metricSubscriber: CrashMetricSubscriber?
    private static let frameCapacity: Int32 = 128
    private static let lineDate: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Diagnostics", isDirectory: true)
    }
    private static var logURL: URL { directory.appendingPathComponent("log.txt") }
    private static var oldLogURL: URL { directory.appendingPathComponent("log.1.txt") }
    private static var signalURL: URL { directory.appendingPathComponent("crash-signal.txt") }
    private static var reportsURL: URL { directory.appendingPathComponent("crashes", isDirectory: true) }

    /// First thing at launch, in the app only (the extensions don't link this file).
    static func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        let fm = FileManager.default
        try? fm.createDirectory(at: reportsURL, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)

        // What the last run's crash handler wrote.
        if let data = try? Data(contentsOf: signalURL), !data.isEmpty {
            let when = (try? fm.attributesOfItem(atPath: signalURL.path)[.modificationDate] as? Date) ?? Date()
            saveReport(data, name: "\(fileStamp(when))-crash.txt")
        }

        logFD = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if logFD >= 0 {
            var info = stat()
            logBytes = fstat(logFD, &info) == 0 ? UInt64(info.st_size) : 0
        }
        crashFD = open(signalURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)

        let headerText = "\n=== \(launchDescription()) ===\n"
        writeLocked("\(lineDate.string(from: Date())) \(headerText.trimmingCharacters(in: .newlines))\n")
        let bytes = Array(headerText.utf8)
        header = UnsafeMutablePointer<UInt8>.allocate(capacity: bytes.count)
        header?.initialize(from: bytes, count: bytes.count)
        headerLength = bytes.count
        frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: Int(frameCapacity))

        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(sig, crashSignalHandler)
        }
        NSSetUncaughtExceptionHandler { exception in
            let text = "Uncaught exception \(exception.name.rawValue): \(exception.reason ?? "")\n"
                + exception.callStackSymbols.joined(separator: "\n") + "\n"
            CrashCapture.writeCrashText(text)
        }

        let subscriber = CrashMetricSubscriber()
        metricSubscriber = subscriber
        MXMetricManager.shared.add(subscriber)
        let past = MXMetricManager.shared.pastDiagnosticPayloads
        if !past.isEmpty {
            DispatchQueue.global(qos: .utility).async { CrashCapture.save(past) }
        }
    }

    static func append(_ message: String) {
        guard started else { return }
        lock.lock()
        defer { lock.unlock() }
        writeLocked("\(lineDate.string(from: Date())) \(message)\n")
    }

    /// Called with `lock` held.
    private static func writeLocked(_ line: String) {
        guard logFD >= 0 else { return }
        let written = Array(line.utf8).withUnsafeBytes { write(logFD, $0.baseAddress, $0.count) }
        if written > 0 { logBytes += UInt64(written) }
        guard logBytes >= logCap else { return }
        _ = rename(logURL.path, oldLogURL.path)
        // The new file takes over the same descriptor number (dup2), so the crash handlers, which read `logFD`
        // without the lock, never write to a closed or reused descriptor (audit 2026-12-10-4 L2).
        let newFD = open(logURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o644)
        guard newFD >= 0 else { return }
        if dup2(newFD, logFD) >= 0 { logBytes = 0 }
        close(newFD)
    }

    /// Delete Account: removes everything under Diagnostics (the log, the rolled log, crash reports), which can hold
    /// txids, room names and node addresses, then carries on in a fresh empty log. The open descriptors keep their
    /// numbers (dup2), so the crash handlers stay safe (audit 2026-12-10-4 L3).
    static func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.removeItem(at: directory)
        guard started else { return }
        try? fm.createDirectory(at: reportsURL, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        if logFD >= 0 {
            let newFD = open(logURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o644)
            if newFD >= 0 {
                _ = dup2(newFD, logFD)
                close(newFD)
            }
        }
        logBytes = 0
        if crashFD >= 0 {
            let newFD = open(signalURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            if newFD >= 0 {
                _ = dup2(newFD, crashFD)
                close(newFD)
            }
        }
    }

    /// An uncaught exception: Swift can still run, so it writes the symbols it's given. The abort that follows
    /// adds the signal's own stack.
    fileprivate static func writeCrashText(_ text: String) {
        Array(("\n" + text).utf8).withUnsafeBytes { raw in
            if crashFD >= 0 { _ = write(crashFD, raw.baseAddress, raw.count) }
            if logFD >= 0 { _ = write(logFD, raw.baseAddress, raw.count) }
        }
    }

    /// Only async-signal-safe calls: write, backtrace, backtrace_symbols_fd, signal, raise. No allocation.
    private static let crashSignalHandler: @convention(c) (Int32) -> Void = { sig in
        CrashCapture.writeSignal(sig, to: CrashCapture.crashFD)
        CrashCapture.writeSignal(sig, to: CrashCapture.logFD)
        // Then die as before, so iOS's own crash report is made too.
        signal(sig, SIG_DFL)
        raise(sig)
    }

    private static func writeSignal(_ sig: Int32, to fd: Int32) {
        guard fd >= 0 else { return }
        if let header { _ = write(fd, header, headerLength) }
        let prefix: StaticString = "Crash: signal "
        _ = write(fd, prefix.utf8Start, prefix.utf8CodeUnitCount)
        var digits: (UInt8, UInt8, UInt8) = (UInt8(48 + (sig / 10) % 10), UInt8(48 + sig % 10), 10)
        withUnsafeBytes(of: &digits) { _ = write(fd, $0.baseAddress, 3) }
        if let frames {
            let count = backtrace(frames, frameCapacity)
            backtrace_symbols_fd(frames, count, fd)
        }
    }

    fileprivate static func save(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            saveReport(payload.jsonRepresentation(), name: "\(fileStamp(payload.timeStampEnd))-metrickit")
        }
    }

    /// Saved once each (by content), the newest `keptReports` kept.
    private static func saveReport(_ data: Data, name: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: reportsURL, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: data).prefix(4).map { String(format: "%02x", $0) }.joined()
        let fileName = name.hasSuffix(".txt")
            ? name.replacingOccurrences(of: ".txt", with: "-\(digest).txt")
            : "\(name)-\(digest).json"
        let url = reportsURL.appendingPathComponent(fileName)
        guard !fm.fileExists(atPath: url.path) else { return }
        try? data.write(to: url, options: .atomic)
        let files = (try? fm.contentsOfDirectory(at: reportsURL, includingPropertiesForKeys: nil)) ?? []
        for old in files.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).dropFirst(keptReports) {
            try? fm.removeItem(at: old)
        }
    }

    /// The log across launches, then each crash report, for Diagnostics' file.
    static func exportFiles() -> [(name: String, data: Data)] {
        var out: [(name: String, data: Data)] = []
        lock.lock()
        var history = (try? Data(contentsOf: oldLogURL)) ?? Data()
        history.append((try? Data(contentsOf: logURL)) ?? Data())
        lock.unlock()
        if !history.isEmpty { out.append(("log-history.txt", history)) }
        let files = (try? FileManager.default.contentsOfDirectory(at: reportsURL, includingPropertiesForKeys: nil)) ?? []
        for file in files.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            if let data = try? Data(contentsOf: file) { out.append(("crashes/\(file.lastPathComponent)", data)) }
        }
        return out
    }

    private static func fileStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
        return f.string(from: date)
    }

    /// "Launch K 5.5.1 (96), binary <UUID>, loaded at 0x…": what a stack's addresses need to be symbolicated.
    private static func launchDescription() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        var uuid = "?"
        var address = "?"
        let executable = Bundle.main.executablePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let count = _dyld_image_count()
        let index = (0..<count).first { index in
            guard let name = _dyld_get_image_name(index) else { return false }
            return URL(fileURLWithPath: String(cString: name)).resolvingSymlinksInPath().path == executable
        } ?? 0
        if count > 0, let image = _dyld_get_image_header(index) {
            address = "0x" + String(UInt(bitPattern: image), radix: 16)
            var command = UnsafeRawPointer(image).advanced(by: MemoryLayout<mach_header_64>.size)
            for _ in 0..<image.pointee.ncmds {
                let load = command.loadUnaligned(as: load_command.self)
                if load.cmd == UInt32(LC_UUID) {
                    uuid = UUID(uuid: command.loadUnaligned(as: uuid_command.self).uuid).uuidString
                    break
                }
                command = command.advanced(by: Int(load.cmdsize))
            }
        }
        return "Launch K \(version) (\(build)), iOS \(ProcessInfo.processInfo.operatingSystemVersionString), binary \(uuid), loaded at \(address)"
    }
}

private final class CrashMetricSubscriber: NSObject, MXMetricManagerSubscriber {
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        CrashCapture.save(payloads)
    }
}
