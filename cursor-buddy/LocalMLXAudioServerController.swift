//
//  LocalMLXAudioServerController.swift
//  cursor-buddy
//
//  Manages the local `mlx_audio.server` child process for OpenClicky's local
//  speech-to-text and text-to-speech provider. Never loads ML models inside the
//  app process — models remain owned and lazily loaded by the server process.
//

import AppKit
import Combine
import Darwin
import Foundation

private nonisolated func localMLXAudioServerAtExitHandler() {
    LocalMLXAudioProcessRegistry.shared.terminateAllSynchronously(
        reason: "atexit",
        gracePeriod: LocalMLXAudioServerController.terminationGracePeriodSeconds
    )
}

private nonisolated func localMLXAudioNoOpSignalHandler(_ signalNumber: Int32) {}

private nonisolated final class LocalMLXAudioManagedProcess: @unchecked Sendable {
    let pid: pid_t
    let pgid: pid_t
    let logFilePath: String

    let terminationLock = NSLock()
    private let stateLock = NSLock()
    private var hasExited: Bool = false
    private var exitStatusValue: Int32 = 0
    private var exitReasonValue: Process.TerminationReason = .exit
    private var terminationExpected: Bool = false
    private var exitSource: DispatchSourceProcess?

    init(pid: pid_t, pgid: pid_t, logFilePath: String) {
        self.pid = pid
        self.pgid = pgid
        self.logFilePath = logFilePath
    }

    func installExitWatcher(
        queue: DispatchQueue,
        onUnexpectedExit: @escaping @Sendable (pid_t, pid_t, Int32, Process.TerminationReason) -> Void
    ) {
        stateLock.lock()
        if hasExited || terminationExpected {
            stateLock.unlock()
            return
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.handleProcessExitEvent(onUnexpectedExit: onUnexpectedExit)
        }
        self.exitSource = source
        source.resume()
        stateLock.unlock()

        // Catch the narrow race where the child exited before the watcher was resumed.
        if pollReapIfExited() {
            handleProcessExitEvent(onUnexpectedExit: onUnexpectedExit)
        }
    }

    func markTerminationExpected() {
        stateLock.lock()
        terminationExpected = true
        let source = exitSource
        exitSource = nil
        stateLock.unlock()
        source?.cancel()
    }

    var isRunning: Bool {
        !pollReapIfExited()
    }

    var terminationStatus: Int32 {
        _ = pollReapIfExited()
        stateLock.lock()
        let value = exitStatusValue
        stateLock.unlock()
        return value
    }

    var terminationReason: Process.TerminationReason {
        _ = pollReapIfExited()
        stateLock.lock()
        let value = exitReasonValue
        stateLock.unlock()
        return value
    }

    var isProcessGroupAlive: Bool {
        _ = pollReapIfExited()
        return Self.isProcessGroupAlive(pgid: pgid)
    }

    @discardableResult
    func pollReapIfExited() -> Bool {
        stateLock.lock()
        if hasExited {
            stateLock.unlock()
            return true
        }
        var rawStatus: Int32 = 0
        let result = Darwin.waitpid(pid, &rawStatus, WNOHANG)
        if result == pid {
            let decoded = Self.decodeWaitStatus(rawStatus)
            hasExited = true
            exitStatusValue = decoded.status
            exitReasonValue = decoded.reason
            let source = exitSource
            exitSource = nil
            stateLock.unlock()
            source?.cancel()
            return true
        } else if result == -1 && errno == ECHILD {
            hasExited = true
            let source = exitSource
            exitSource = nil
            stateLock.unlock()
            source?.cancel()
            return true
        }
        stateLock.unlock()
        return false
    }

    private func handleProcessExitEvent(
        onUnexpectedExit: @escaping @Sendable (pid_t, pid_t, Int32, Process.TerminationReason) -> Void
    ) {
        _ = pollReapIfExited()
        stateLock.lock()
        let shouldNotify = hasExited && !terminationExpected
        if shouldNotify {
            terminationExpected = true
        }
        let status = exitStatusValue
        let reason = exitReasonValue
        let source = exitSource
        exitSource = nil
        stateLock.unlock()
        source?.cancel()

        if shouldNotify {
            onUnexpectedExit(pid, pgid, status, reason)
        }
    }

    static func isProcessGroupAlive(pgid: pid_t) -> Bool {
        let appPGID = Darwin.getpgrp()
        guard pgid > 0, pgid != appPGID else { return false }
        let result = Darwin.kill(-pgid, 0)
        if result == 0 {
            return true
        }
        return errno == EPERM
    }

    private static func decodeWaitStatus(_ rawStatus: Int32) -> (status: Int32, reason: Process.TerminationReason) {
        let signalBits = rawStatus & 0x7f
        if signalBits == 0 {
            return ((rawStatus >> 8) & 0xff, .exit)
        } else if signalBits != 0x7f {
            return (signalBits, .uncaughtSignal)
        } else {
            return (rawStatus, .exit)
        }
    }
}

private nonisolated final class LocalMLXAudioProcessRegistry: @unchecked Sendable {
    static let shared = LocalMLXAudioProcessRegistry()

    private let lock = NSLock()
    private let signalQueue = DispatchQueue(
        label: "com.jkneen.openclicky.local-mlx-audio.signals",
        qos: .userInitiated
    )
    private var trackedProcesses: [pid_t: LocalMLXAudioManagedProcess] = [:]
    private var handlersInstalled: Bool = false
    private var appTerminating: Bool = false
    private var fatalSignalHandled: Bool = false
    private var sigintSource: DispatchSourceSignal?
    private var sigtermSource: DispatchSourceSignal?

    var isAppTerminating: Bool {
        lock.lock()
        let value = appTerminating
        lock.unlock()
        return value
    }

    func installProcessExitHandlersIfNeeded() {
        lock.lock()
        if handlersInstalled {
            lock.unlock()
            return
        }
        handlersInstalled = true

        // Register atexit cleanup for normal C exit() paths.
        _ = Darwin.atexit(localMLXAudioServerAtExitHandler)

        // Use a caught no-op signal handler instead of SIG_IGN so DispatchSourceSignal
        // receives SIGINT/SIGTERM while other child processes spawned via Foundation.Process
        // still inherit default SIG_DFL across exec.
        _ = Darwin.signal(SIGINT, localMLXAudioNoOpSignalHandler)
        _ = Darwin.signal(SIGTERM, localMLXAudioNoOpSignalHandler)

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        intSource.setEventHandler { [weak self] in
            self?.handleFatalSignal(SIGINT, name: "SIGINT")
        }
        intSource.resume()
        self.sigintSource = intSource

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        termSource.setEventHandler { [weak self] in
            self?.handleFatalSignal(SIGTERM, name: "SIGTERM")
        }
        termSource.resume()
        self.sigtermSource = termSource
        lock.unlock()

        print("[LocalMLXAudioServer] Installed process-exit cleanup handlers (atexit + SIGINT/SIGTERM DispatchSourceSignal).")
    }

    func register(_ process: LocalMLXAudioManagedProcess) -> Bool {
        lock.lock()
        if appTerminating {
            lock.unlock()
            return false
        }
        trackedProcesses[process.pgid] = process
        lock.unlock()
        return true
    }

    func unregister(pgid: pid_t) {
        lock.lock()
        trackedProcesses.removeValue(forKey: pgid)
        lock.unlock()
    }

    func terminateManagedProcess(
        _ process: LocalMLXAudioManagedProcess,
        reason: String,
        gracePeriod: TimeInterval
    ) {
        Self.terminateProcessGroup(process, reason: reason, gracePeriod: gracePeriod)
        unregister(pgid: process.pgid)
    }

    func terminateAllSynchronously(
        reason: String,
        gracePeriod: TimeInterval,
        markAppTerminating: Bool = true
    ) {
        lock.lock()
        if markAppTerminating {
            appTerminating = true
        }
        let processes = Array(trackedProcesses.values)
        lock.unlock()

        guard !processes.isEmpty else { return }

        for process in processes {
            Self.terminateProcessGroup(process, reason: reason, gracePeriod: gracePeriod)
            unregister(pgid: process.pgid)
        }
    }

    private func handleFatalSignal(_ signalNumber: Int32, name: String) {
        lock.lock()
        if fatalSignalHandled {
            lock.unlock()
            return
        }
        fatalSignalHandled = true
        appTerminating = true
        let intSource = sigintSource
        let termSource = sigtermSource
        sigintSource = nil
        sigtermSource = nil
        lock.unlock()

        intSource?.cancel()
        termSource?.cancel()

        print("[LocalMLXAudioServer] Received \(name); terminating managed mlx_audio.server process group(s) before exiting.")
        terminateAllSynchronously(
            reason: "signal_\(name)",
            gracePeriod: LocalMLXAudioServerController.terminationGracePeriodSeconds,
            markAppTerminating: true
        )

        _ = Darwin.signal(signalNumber, SIG_DFL)
        _ = Darwin.raise(signalNumber)
    }

    static func terminateProcessGroup(
        _ process: LocalMLXAudioManagedProcess,
        reason: String,
        gracePeriod: TimeInterval
    ) {
        process.terminationLock.lock()
        defer { process.terminationLock.unlock() }

        process.markTerminationExpected()

        let pid = process.pid
        let pgid = process.pgid
        let appPGID = Darwin.getpgrp()
        guard pgid > 0, pgid != appPGID else {
            logLifecycle(
                "[LocalMLXAudioServer] Stop (\(reason)): refusing to signal invalid or app process group (PID \(pid), PGID \(pgid), app PGID \(appPGID)).",
                logFilePath: process.logFilePath
            )
            return
        }

        if !process.isProcessGroupAlive {
            logLifecycle(
                "[LocalMLXAudioServer] Stop (\(reason)): process group PGID \(pgid) (PID \(pid)) already exited.",
                logFilePath: process.logFilePath
            )
            return
        }

        let effectiveGrace = max(0.1, gracePeriod)
        logLifecycle(
            "[LocalMLXAudioServer] Stop (\(reason)): sending SIGTERM to process group PGID \(pgid) (PID \(pid)), grace \(String(format: "%.1f", effectiveGrace))s.",
            logFilePath: process.logFilePath
        )

        let startedAt = Date()
        let termResult = Darwin.kill(-pgid, SIGTERM)
        if termResult != 0 {
            let termErrno = errno
            if termErrno == ESRCH {
                _ = process.pollReapIfExited()
                logLifecycle(
                    "[LocalMLXAudioServer] Stop (\(reason)): process group PGID \(pgid) (PID \(pid)) exited before SIGTERM (ESRCH).",
                    logFilePath: process.logFilePath
                )
                return
            }
            let errorText = strerror(termErrno).map { String(cString: $0) } ?? "errno \(termErrno)"
            logLifecycle(
                "[LocalMLXAudioServer] Stop (\(reason)): SIGTERM to PGID \(pgid) failed (\(termErrno): \(errorText)).",
                logFilePath: process.logFilePath
            )
        }

        let deadline = startedAt.addingTimeInterval(effectiveGrace)
        while Date() < deadline {
            if !process.isProcessGroupAlive {
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                logLifecycle(
                    "[LocalMLXAudioServer] Stop (\(reason)): process group PGID \(pgid) (PID \(pid)) exited cleanly after SIGTERM in \(elapsedMs)ms.",
                    logFilePath: process.logFilePath
                )
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        if !process.isProcessGroupAlive {
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            logLifecycle(
                "[LocalMLXAudioServer] Stop (\(reason)): process group PGID \(pgid) (PID \(pid)) exited cleanly after SIGTERM in \(elapsedMs)ms.",
                logFilePath: process.logFilePath
            )
            return
        }

        logLifecycle(
            "[LocalMLXAudioServer] Stop (\(reason)): process group PGID \(pgid) (PID \(pid)) still alive after \(String(format: "%.1f", effectiveGrace))s; escalating to SIGKILL.",
            logFilePath: process.logFilePath
        )
        let killResult = Darwin.kill(-pgid, SIGKILL)
        if killResult != 0 {
            let killErrno = errno
            if killErrno != ESRCH {
                let errorText = strerror(killErrno).map { String(cString: $0) } ?? "errno \(killErrno)"
                logLifecycle(
                    "[LocalMLXAudioServer] Stop (\(reason)): SIGKILL to PGID \(pgid) failed (\(killErrno): \(errorText)).",
                    logFilePath: process.logFilePath
                )
            }
        }

        let killDeadline = Date().addingTimeInterval(0.5)
        while Date() < killDeadline {
            if !process.isProcessGroupAlive {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        if !process.isProcessGroupAlive {
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            logLifecycle(
                "[LocalMLXAudioServer] Stop (\(reason)): process group PGID \(pgid) (PID \(pid)) terminated after SIGKILL (\(elapsedMs)ms total).",
                logFilePath: process.logFilePath
            )
        } else {
            logLifecycle(
                "[LocalMLXAudioServer] Stop (\(reason)): WARNING process group PGID \(pgid) (PID \(pid)) still reported alive after SIGKILL.",
                logFilePath: process.logFilePath
            )
        }
    }

    static func logLifecycle(_ message: String, logFilePath: String?) {
        print(message)
        guard let logFilePath, !logFilePath.isEmpty else { return }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        let fd = Darwin.open(logFilePath, O_WRONLY | O_APPEND)
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        line.withCString { ptr in
            _ = Darwin.write(fd, ptr, strlen(ptr))
        }
    }
}

nonisolated enum LocalMLXAudioServerState: Equatable, Sendable {
    case stopped
    case starting
    case running
    case failed(String)

    var displayLabel: String {
        switch self {
        case .stopped:
            return "Stopped"
        case .starting:
            return "Starting..."
        case .running:
            return "Running"
        case .failed:
            return "Failed"
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var isStarting: Bool {
        if case .starting = self { return true }
        return false
    }

    var failureMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

nonisolated struct LocalMLXAudioServerConfiguration: Equatable, Sendable {
    let pythonPath: String
    let usesExplicitPythonPath: Bool
    let host: String
    let port: Int
    let sttModelID: String
    let ttsModelID: String

    /// Loopback host to probe when `host` is a wildcard bind address.
    var probeHost: String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "0.0.0.0" || trimmed == "::" || trimmed == "[::]" {
            return "127.0.0.1"
        }
        return trimmed
    }

    var baseURLString: String {
        AppBundleConfiguration.localAudioBaseURLString(host: host, port: port)
    }

    var probeBaseURLString: String {
        AppBundleConfiguration.localAudioBaseURLString(host: probeHost, port: port)
    }

    var modelsURL: URL? {
        guard let baseURL = LocalMLXAudioEndpoint.normalizedBaseURL(from: probeBaseURLString) else {
            return nil
        }
        return LocalMLXAudioEndpoint.modelsURL(baseURL: baseURL)
    }
}

private nonisolated enum LocalMLXAudioProbeResult: Sendable {
    case mlxAudioRunning
    case nothingListening
    case portUsedByOtherService(String)
}

@MainActor
final class LocalMLXAudioServerController: ObservableObject {
    static let shared = LocalMLXAudioServerController()

    @Published private(set) var state: LocalMLXAudioServerState = .stopped
    @Published private(set) var statusDetail: String = "Server stopped."
    @Published private(set) var currentLogFileURL: URL?
    @Published private(set) var managesChildProcess: Bool = false
    @Published private(set) var activeConfiguration: LocalMLXAudioServerConfiguration?
    @Published private(set) var serverPID: Int32?
    @Published private(set) var serverPGID: Int32?

    private static let pollIntervalSeconds: TimeInterval = 0.5
    private static let startupTimeoutSeconds: TimeInterval = 60.0
    nonisolated static let stopGracePeriodSeconds: TimeInterval = 3.0
    nonisolated static let terminationGracePeriodSeconds: TimeInterval = 3.0
    private static let failureTailLineCount = 20

    private let fileManager: FileManager
    private let bundleIdentifier: String
    private let probeSession: URLSession
    private let processMonitorQueue = DispatchQueue(
        label: "com.jkneen.openclicky.local-mlx-audio.process-monitor",
        qos: .utility
    )

    private var managedProcess: LocalMLXAudioManagedProcess?
    private var startupTask: Task<Void, Never>?
    private var activeLaunchToken: UUID?
    private var willTerminateObserver: NSObjectProtocol?

    init(
        fileManager: FileManager = .default,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) {
        self.fileManager = fileManager
        self.bundleIdentifier = {
            let trimmed = (bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "com.jkneen.openclicky" : trimmed
        }()

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.0
        config.timeoutIntervalForResource = 3.0
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        self.probeSession = URLSession(configuration: config)

        LocalMLXAudioProcessRegistry.shared.installProcessExitHandlersIfNeeded()

        // Observe NSApplication.willTerminateNotification synchronously (queue: nil) so the
        // server process group is stopped before NSApplication.terminate calls exit().
        self.willTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            LocalMLXAudioProcessRegistry.shared.terminateAllSynchronously(
                reason: "nsapplication_will_terminate",
                gracePeriod: LocalMLXAudioServerController.terminationGracePeriodSeconds
            )
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.finishTerminationStateUpdate()
                }
            }
        }
    }

    deinit {
        startupTask?.cancel()
        probeSession.invalidateAndCancel()
        if let observer = willTerminateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let process = managedProcess {
            LocalMLXAudioProcessRegistry.shared.terminateManagedProcess(
                process,
                reason: "controller_deinit",
                gracePeriod: Self.terminationGracePeriodSeconds
            )
        }
    }

    /// Resolved log file path (the active/last log file when available, otherwise the log directory).
    var resolvedLogPath: String {
        if let currentLogFileURL {
            return currentLogFileURL.path
        }
        let directoryURL = Self.logDirectoryURL(fileManager: fileManager)
        if let latest = Self.mostRecentLogFileURL(in: directoryURL, fileManager: fileManager) {
            return latest.path
        }
        return directoryURL.path
    }

    /// Short process-group identity line shown in Settings so leaks or orphan processes are visible.
    var processIdentitySummary: String {
        if let pid = serverPID, let pgid = serverPGID {
            return "Server PID \(pid) / Process group \(pgid)"
        }
        if state.isRunning && !managesChildProcess {
            return "Server PID / Process group: external (not managed by OpenClicky)"
        }
        return "Server PID / Process group: none"
    }

    /// True when the server is running with settings different from the currently saved Settings fields.
    var hasPendingConfigurationChanges: Bool {
        guard state.isRunning, let activeConfiguration else { return false }
        guard case .success(let liveConfig) = readLiveConfiguration() else { return true }
        return activeConfiguration != liveConfig
    }

    /// Compact multi-line summary of server state, process identity, log path, and recent log tail.
    var diagnosticsSummary: String {
        var headerParts: [String] = [state.displayLabel]
        let trimmedDetail = statusDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDetail.isEmpty {
            headerParts.append(trimmedDetail)
        }
        headerParts.append(processIdentitySummary)
        headerParts.append("log: \(resolvedLogPath)")

        let header = headerParts.joined(separator: " — ")
        let logTail = currentOrRecentLogTail()
        guard !logTail.isEmpty else {
            return header
        }
        return "\(header)\nLast log lines:\n\(logTail)"
    }

    // MARK: - Public Lifecycle

    /// Starts the local mlx-audio server when needed and waits until GET /v1/models answers as mlx-audio.
    func awaitReadyForRequest(timeout: TimeInterval = 75) async -> Result<Void, LocalMLXAudioServerError> {
        let startedAt = Date()
        let effectiveTimeout = max(0, timeout)
        let deadline = startedAt.addingTimeInterval(effectiveTimeout)

        if !state.isRunning {
            ensureStarted()
        }

        while !state.isRunning {
            if case .failed(let message) = state {
                return .failure(LocalMLXAudioServerError(message: message))
            }
            if Task.isCancelled {
                return .failure(LocalMLXAudioServerError(
                    message: "Cancelled while waiting for local mlx-audio server (state: \(state.displayLabel) — \(statusDetail)). Log: \(resolvedLogPath)"
                ))
            }

            let now = Date()
            if now >= deadline {
                let elapsedSeconds = Int(now.timeIntervalSince(startedAt).rounded())
                let logTail = currentOrRecentLogTail()
                var message = "Timed out after \(elapsedSeconds) s waiting for local mlx-audio server (state: \(state.displayLabel) — \(statusDetail)). Log: \(resolvedLogPath)"
                if !logTail.isEmpty {
                    message += "\n\nLast log lines:\n\(logTail)"
                }
                return .failure(LocalMLXAudioServerError(message: message))
            }

            let remaining = deadline.timeIntervalSince(now)
            let sleepSeconds = min(Self.pollIntervalSeconds, max(0, remaining))
            let sleepNanoseconds = UInt64(sleepSeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: sleepNanoseconds)
        }

        let config: LocalMLXAudioServerConfiguration
        switch readLiveConfiguration() {
        case .success(let resolved):
            config = resolved
        case .failure(let error):
            return .failure(LocalMLXAudioServerError(message: error.message))
        }

        guard let modelsURL = config.modelsURL else {
            return .failure(LocalMLXAudioServerError(
                message: "Invalid local mlx-audio address: \(config.baseURLString)"
            ))
        }

        let probe = await Self.probeServer(
            modelsURL: modelsURL,
            host: config.probeHost,
            port: config.port,
            session: probeSession
        )

        switch probe {
        case .mlxAudioRunning:
            return .success(Void())
        case .portUsedByOtherService(let message):
            return .failure(LocalMLXAudioServerError(message: message))
        case .nothingListening:
            return .failure(LocalMLXAudioServerError(
                message: "Port \(config.port) on \(config.probeHost) is not answering (mlx-audio server not running)."
            ))
        }
    }

    /// Ensures the local `mlx_audio.server` is reachable:
    /// 1. Checks `GET http://127.0.0.1:<port>/v1/models` (or configured host).
    /// 2. If already running as mlx-audio, updates UI state without spawning a second instance.
    /// 3. If nothing answers, runs preflight checks, launches the supervised server in its own
    ///    process group via `posix_spawn`, and polls every 0.5 s for up to 60 s.
    func ensureStarted() {
        guard !LocalMLXAudioProcessRegistry.shared.isAppTerminating else { return }

        let configResult = readLiveConfiguration()
        let config: LocalMLXAudioServerConfiguration
        switch configResult {
        case .success(let resolved):
            config = resolved
        case .failure(let error):
            fail(with: error.message)
            return
        }

        stopChatEndpointIfRunning()

        // Never spawn a second instance when already starting or running for the same configuration.
        if state.isStarting, activeConfiguration == config {
            return
        }
        if state.isRunning, activeConfiguration == config {
            if let process = managedProcess, process.isRunning {
                return
            }
            if !managesChildProcess {
                // External instance was already detected; verify once without spawning a second copy.
                let token = beginNewLaunchCycle(for: config, keepRunningState: true)
                startupTask = Task { [weak self] in
                    await self?.verifyExternalOrStart(config: config, launchToken: token)
                }
                return
            }
        }

        // If our own managed process group is running with an old config, stop it cleanly and wait
        // for the process group to exit before probing/launching the new instance.
        var previousProcessToWait: LocalMLXAudioManagedProcess?
        if let existing = managedProcess {
            managedProcess = nil
            serverPID = nil
            serverPGID = nil
            managesChildProcess = false
            if existing.isProcessGroupAlive {
                previousProcessToWait = existing
                terminateManagedProcessAsync(
                    existing,
                    reason: "reconfigure",
                    gracePeriod: Self.stopGracePeriodSeconds
                )
            } else {
                LocalMLXAudioProcessRegistry.shared.unregister(pgid: existing.pgid)
            }
        }

        let launchToken = beginNewLaunchCycle(for: config, keepRunningState: false)
        startupTask = Task { [weak self] in
            if let previousProcessToWait {
                await Self.waitForProcessGroupExit(
                    previousProcessToWait,
                    timeout: Self.stopGracePeriodSeconds + 0.5
                )
            }
            guard let self, self.activeLaunchToken == launchToken, !Task.isCancelled else { return }
            await self.runStartSequence(config: config, launchToken: launchToken)
        }
    }

    /// Stops any server process group started by OpenClicky (SIGTERM to `-pgid`, wait up to ~3 s,
    /// then SIGKILL to `-pgid`).
    func stop(reason: String = "explicit_stop") {
        startupTask?.cancel()
        startupTask = nil
        activeLaunchToken = nil

        if let process = managedProcess {
            let pid = process.pid
            let pgid = process.pgid
            managedProcess = nil
            serverPID = nil
            serverPGID = nil
            managesChildProcess = false
            activeConfiguration = nil
            state = .stopped
            statusDetail = "Server stopped (PID \(pid), PGID \(pgid))."
            terminateManagedProcessAsync(
                process,
                reason: reason,
                gracePeriod: Self.stopGracePeriodSeconds
            )
            return
        }

        let wasExternal = state.isRunning && !managesChildProcess
        serverPID = nil
        serverPGID = nil
        managesChildProcess = false
        activeConfiguration = nil
        state = .stopped
        if wasExternal {
            statusDetail = "Disconnected (server was started outside OpenClicky and was not terminated)."
        } else {
            statusDetail = "Server stopped."
        }
    }

    /// Stops the managed process group (waiting for it to exit so the port frees) and starts again.
    func restart() {
        stopChatEndpointIfRunning()
        let previousProcess = managedProcess
        stop(reason: "restart")
        if let previousProcess, previousProcess.isProcessGroupAlive {
            let token = UUID()
            activeLaunchToken = token
            state = .starting
            statusDetail = "Restarting local mlx-audio server..."
            startupTask = Task { [weak self] in
                await Self.waitForProcessGroupExit(
                    previousProcess,
                    timeout: Self.stopGracePeriodSeconds + 0.5
                )
                guard let self, self.activeLaunchToken == token, !Task.isCancelled else { return }
                self.activeLaunchToken = nil
                self.state = .stopped
                self.ensureStarted()
            }
        } else {
            ensureStarted()
        }
    }

    /// Synchronous shutdown for `applicationWillTerminate` / `NSApplication.willTerminateNotification`:
    /// sends SIGTERM to the entire process group (`-pgid`), waits up to `gracePeriod` (~3 s),
    /// then sends SIGKILL to `-pgid` so no orphan Python server or worker grandchildren remain.
    func stopForAppTermination(
        reason: String = "application_will_terminate",
        gracePeriod: TimeInterval = terminationGracePeriodSeconds
    ) {
        finishTerminationStateUpdate()
        LocalMLXAudioProcessRegistry.shared.terminateAllSynchronously(
            reason: reason,
            gracePeriod: gracePeriod,
            markAppTerminating: true
        )
    }

    private func finishTerminationStateUpdate() {
        startupTask?.cancel()
        startupTask = nil
        activeLaunchToken = nil
        managedProcess = nil
        serverPID = nil
        serverPGID = nil
        managesChildProcess = false
        activeConfiguration = nil
        state = .stopped
        statusDetail = "Server stopped."
    }

    // MARK: - Startup Sequence

    /// Stops the local chat endpoint if active so only one local Python model server runs at a time.
    private func stopChatEndpointIfRunning() {
        let chatRuntime = OpenClickyLocalInferenceRuntimeManager.shared
        switch chatRuntime.state.phase {
        case .starting, .running:
            chatRuntime.stop()
            print("[LocalMLXAudioServer] Stopped chat endpoint: only one local model server is allowed.")
        case .stopped, .failed:
            break
        }
    }

    private func beginNewLaunchCycle(
        for config: LocalMLXAudioServerConfiguration,
        keepRunningState: Bool
    ) -> UUID {
        startupTask?.cancel()
        startupTask = nil
        let token = UUID()
        activeLaunchToken = token
        activeConfiguration = config
        if !keepRunningState {
            state = .starting
            statusDetail = "Checking \(config.probeBaseURLString)/v1/models..."
        }
        return token
    }

    private func verifyExternalOrStart(
        config: LocalMLXAudioServerConfiguration,
        launchToken: UUID
    ) async {
        guard let modelsURL = config.modelsURL else {
            fail(with: "Invalid local mlx-audio address: \(config.baseURLString)")
            return
        }
        let probe = await Self.probeServer(
            modelsURL: modelsURL,
            host: config.probeHost,
            port: config.port,
            session: probeSession
        )
        guard activeLaunchToken == launchToken, !Task.isCancelled else { return }
        if case .mlxAudioRunning = probe {
            state = .running
            statusDetail = "Running (external server at \(config.baseURLString))."
            return
        }
        state = .starting
        statusDetail = "Starting local mlx-audio server on \(config.host):\(config.port)..."
        await runStartSequence(config: config, launchToken: launchToken)
    }

    private func runStartSequence(
        config: LocalMLXAudioServerConfiguration,
        launchToken: UUID
    ) async {
        guard !LocalMLXAudioProcessRegistry.shared.isAppTerminating else { return }
        guard let modelsURL = config.modelsURL else {
            fail(with: "Invalid local mlx-audio address: \(config.baseURLString)")
            return
        }

        // Step 1: Check whether something is already listening on the port.
        let initialProbe = await Self.probeServer(
            modelsURL: modelsURL,
            host: config.probeHost,
            port: config.port,
            session: probeSession
        )
        guard activeLaunchToken == launchToken, !Task.isCancelled else { return }

        switch initialProbe {
        case .mlxAudioRunning:
            managedProcess = nil
            serverPID = nil
            serverPGID = nil
            managesChildProcess = false
            activeConfiguration = config
            state = .running
            statusDetail = "Connected to running server at \(config.baseURLString)."
            print("[LocalMLXAudioServer] Reusing already-running mlx-audio server at \(modelsURL.absoluteString)")
            return

        case .portUsedByOtherService(let message):
            fail(with: message)
            return

        case .nothingListening:
            break
        }

        // Step 2: Honest preflight checks before launching Python.
        if let preflightFailure = runPreflightChecks(for: config) {
            fail(with: preflightFailure)
            return
        }

        // Step 3: Prepare writable log directory, log file, and writable working directory.
        let logDirectoryURL = Self.logDirectoryURL(fileManager: fileManager)
        let workingDirectoryURL = Self.workingDirectoryURL(
            fileManager: fileManager,
            bundleIdentifier: bundleIdentifier
        )

        do {
            try ensureWritableDirectory(at: logDirectoryURL, label: "log directory")
            try ensureWritableDirectory(at: workingDirectoryURL, label: "working directory")
        } catch {
            fail(with: error.localizedDescription)
            return
        }

        let logFileURL = logDirectoryURL.appendingPathComponent(Self.makeLogFilename(), isDirectory: false)
        let serverArguments = [
            "-m", "mlx_audio.server",
            "--host", config.host,
            "--port", String(config.port),
            "--log-dir", logDirectoryURL.path
        ]
        let commandLineDisplay = Self.formatShellCommand(
            executablePath: config.pythonPath,
            arguments: serverArguments
        )

        let parentPID = Darwin.getpid()
        do {
            let header = Self.makeLogHeader(
                commandLine: commandLineDisplay,
                workingDirectoryPath: workingDirectoryURL.path,
                logDirectoryPath: logDirectoryURL.path,
                logFilePath: logFileURL.path,
                parentPID: parentPID
            )
            try Data(header.utf8).write(to: logFileURL, options: .atomic)
        } catch {
            fail(with: "Could not create server log file at \(logFileURL.path): \(error.localizedDescription)")
            return
        }

        currentLogFileURL = logFileURL

        guard activeLaunchToken == launchToken,
              !Task.isCancelled,
              !LocalMLXAudioProcessRegistry.shared.isAppTerminating else {
            return
        }

        stopChatEndpointIfRunning()

        // Step 4: Launch the server under our orphan-watchdog shell supervisor in its own process group.
        let wrapperArguments = [
            "/bin/sh",
            "-c",
            Self.supervisorWrapperScript,
            "openclicky-mlx-audio-supervisor",
            String(parentPID),
            workingDirectoryURL.path,
            config.pythonPath
        ] + serverArguments
        let environment = Self.makeChildEnvironment(pythonPath: config.pythonPath)

        statusDetail = "Launching mlx-audio server on \(config.host):\(config.port)..."
        let process: LocalMLXAudioManagedProcess
        do {
            process = try Self.spawnSupervisedProcessGroup(
                wrapperArguments: wrapperArguments,
                environment: environment,
                logFilePath: logFileURL.path
            )
        } catch {
            fail(with: "Failed to launch \(config.pythonPath): \(error.localizedDescription)\nLog: \(logFileURL.path)")
            return
        }

        // Register immediately so any concurrent termination signal or app quit stops this group.
        guard LocalMLXAudioProcessRegistry.shared.register(process) else {
            LocalMLXAudioProcessRegistry.terminateProcessGroup(
                process,
                reason: "spawned_during_app_termination",
                gracePeriod: Self.terminationGracePeriodSeconds
            )
            return
        }

        managedProcess = process
        serverPID = process.pid
        serverPGID = process.pgid
        managesChildProcess = true
        activeConfiguration = config

        process.installExitWatcher(queue: processMonitorQueue) { [weak self] pid, pgid, exitStatus, exitReason in
            LocalMLXAudioProcessRegistry.shared.unregister(pgid: pgid)
            Task { @MainActor [weak self] in
                self?.handleChildProcessTerminated(
                    launchToken: launchToken,
                    pid: pid,
                    pgid: pgid,
                    terminationStatus: exitStatus,
                    terminationReason: exitReason
                )
            }
        }

        let pid = process.pid
        let pgid = process.pgid
        statusDetail = "Starting mlx-audio server (PID \(pid), PGID \(pgid)), waiting for \(modelsURL.absoluteString)..."
        LocalMLXAudioProcessRegistry.logLifecycle(
            "[LocalMLXAudioServer] Started supervised mlx_audio.server (PID \(pid), PGID \(pgid), parent PID \(parentPID)): \(commandLineDisplay)",
            logFilePath: logFileURL.path
        )

        // Step 5: Poll GET /v1/models every 0.5 s for up to 60 s until the server answers.
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(Self.startupTimeoutSeconds)

        while Date() < deadline {
            guard activeLaunchToken == launchToken, !Task.isCancelled else {
                return
            }

            if !process.isRunning {
                process.markTerminationExpected()
                LocalMLXAudioProcessRegistry.shared.unregister(pgid: pgid)
                managedProcess = nil
                serverPID = nil
                serverPGID = nil
                managesChildProcess = false
                let tail = Self.readLastLogLines(from: logFileURL, maxLines: Self.failureTailLineCount)
                let message = Self.formatEarlyExitMessage(
                    exitStatus: process.terminationStatus,
                    exitReason: process.terminationReason,
                    logFilePath: logFileURL.path,
                    tail: tail
                )
                fail(with: message)
                return
            }

            let probe = await Self.probeServer(
                modelsURL: modelsURL,
                host: config.probeHost,
                port: config.port,
                session: probeSession
            )
            guard activeLaunchToken == launchToken, !Task.isCancelled else {
                return
            }

            switch probe {
            case .mlxAudioRunning:
                state = .running
                statusDetail = "Running on \(config.baseURLString) (PID \(pid), PGID \(pgid))."
                LocalMLXAudioProcessRegistry.logLifecycle(
                    "[LocalMLXAudioServer] Server ready at \(modelsURL.absoluteString) (PID \(pid), PGID \(pgid)).",
                    logFilePath: logFileURL.path
                )
                return

            case .portUsedByOtherService(let conflictDetail):
                if !process.isRunning {
                    process.markTerminationExpected()
                    LocalMLXAudioProcessRegistry.shared.unregister(pgid: pgid)
                    let tail = Self.readLastLogLines(from: logFileURL, maxLines: Self.failureTailLineCount)
                    let message = "\(conflictDetail)\n\n" + Self.formatEarlyExitMessage(
                        exitStatus: process.terminationStatus,
                        exitReason: process.terminationReason,
                        logFilePath: logFileURL.path,
                        tail: tail
                    )
                    managedProcess = nil
                    serverPID = nil
                    serverPGID = nil
                    managesChildProcess = false
                    fail(with: message)
                    return
                }

            case .nothingListening:
                break
            }

            let elapsed = Int(Date().timeIntervalSince(startedAt))
            if elapsed >= 2 {
                statusDetail = "Starting mlx-audio server (PID \(pid), PGID \(pgid), \(elapsed)s)... waiting for /v1/models."
            }

            let sleepNanoseconds = UInt64(Self.pollIntervalSeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: sleepNanoseconds)
        }

        // Timed out after 60 s.
        guard activeLaunchToken == launchToken, !Task.isCancelled else { return }

        if let hungProcess = managedProcess {
            managedProcess = nil
            serverPID = nil
            serverPGID = nil
            managesChildProcess = false
            terminateManagedProcessAsync(
                hungProcess,
                reason: "startup_timeout",
                gracePeriod: Self.stopGracePeriodSeconds
            )
        }

        let tail = Self.readLastLogLines(from: logFileURL, maxLines: Self.failureTailLineCount)
        let timeoutMessage = """
        Timed out after \(Int(Self.startupTimeoutSeconds)) s waiting for \(modelsURL.absoluteString).
        Log: \(logFileURL.path)

        Last log lines:
        \(tail)
        """
        fail(with: timeoutMessage)
    }

    private func handleChildProcessTerminated(
        launchToken: UUID,
        pid: Int32,
        pgid: Int32,
        terminationStatus: Int32,
        terminationReason: Process.TerminationReason
    ) {
        guard activeLaunchToken == launchToken else {
            return
        }

        startupTask?.cancel()
        startupTask = nil
        activeLaunchToken = nil
        managedProcess = nil
        serverPID = nil
        serverPGID = nil
        managesChildProcess = false

        let logPath = currentLogFileURL?.path ?? resolvedLogPath
        let tail = currentLogFileURL.map {
            Self.readLastLogLines(from: $0, maxLines: Self.failureTailLineCount)
        } ?? "(no log file recorded)"

        let message = Self.formatEarlyExitMessage(
            exitStatus: terminationStatus,
            exitReason: terminationReason,
            logFilePath: logPath,
            tail: tail
        )
        LocalMLXAudioProcessRegistry.logLifecycle(
            "[LocalMLXAudioServer] Child process (PID \(pid), PGID \(pgid)) exited unexpectedly: status=\(terminationStatus)",
            logFilePath: currentLogFileURL?.path
        )
        fail(with: message)
    }

    private func fail(with message: String) {
        startupTask?.cancel()
        startupTask = nil
        activeLaunchToken = nil
        serverPID = nil
        serverPGID = nil
        state = .failed(message)
        statusDetail = message.components(separatedBy: .newlines).first ?? message
    }

    private func terminateManagedProcessAsync(
        _ process: LocalMLXAudioManagedProcess,
        reason: String,
        gracePeriod: TimeInterval
    ) {
        process.markTerminationExpected()
        DispatchQueue.global(qos: .utility).async {
            LocalMLXAudioProcessRegistry.shared.terminateManagedProcess(
                process,
                reason: reason,
                gracePeriod: gracePeriod
            )
        }
    }

    private static func waitForProcessGroupExit(
        _ process: LocalMLXAudioManagedProcess,
        timeout: TimeInterval
    ) async {
        let deadline = Date().addingTimeInterval(max(0.1, timeout))
        while process.isProcessGroupAlive && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: - Process-Group Spawning & Orphan Watchdog

    /// POSIX `/bin/sh` supervisor launched inside its own process group (`POSIX_SPAWN_SETPGROUP`).
    /// Runs `mlx_audio.server` as a child in the same process group and watches the OpenClicky parent PID
    /// every second: if OpenClicky dies abruptly (Xcode stop, SIGKILL, crash), the watchdog immediately
    /// sends SIGTERM to the whole process group, waits up to ~3 s, and escalates to SIGKILL so neither
    /// Python nor any worker grandchildren can survive as orphans.
    nonisolated private static let supervisorWrapperScript = #"""
    parent_pid="$1"
    work_dir="$2"
    shift 2

    cd "$work_dir" || exit 1

    child_pid=""
    watchdog_pid=""
    stopping=0

    terminate_tree() {
        reason="$1"
        escalate_self="$2"
        if [ "$stopping" -eq 1 ]; then
            return
        fi
        stopping=1
        trap '' TERM INT HUP USR1

        echo "[LocalMLXAudioServer][wrapper] $reason (pgid=$$, child=${child_pid:-none}); sending SIGTERM to process group" >&2
        if [ -n "$watchdog_pid" ]; then
            kill -TERM "$watchdog_pid" 2>/dev/null || true
        fi
        kill -TERM 0 2>/dev/null || true

        if [ "$escalate_self" = "1" ]; then
            (
                sleep 3
                echo "[LocalMLXAudioServer][wrapper] Escalating to SIGKILL for process group $$" >&2
                kill -KILL 0 2>/dev/null || true
            ) &
            killer_pid=$!
            if [ -n "$child_pid" ]; then
                wait "$child_pid" 2>/dev/null || true
            fi
            kill -KILL "$killer_pid" 2>/dev/null || true
            # Ensure any surviving worker grandchildren die once the parent app is gone.
            kill -KILL 0 2>/dev/null || true
            exit 0
        else
            if [ -n "$child_pid" ]; then
                wait "$child_pid" 2>/dev/null || true
            fi
            exit 0
        fi
    }

    trap 'terminate_tree "received_SIGTERM" 0' TERM
    trap 'terminate_tree "received_SIGINT" 0' INT
    trap 'terminate_tree "received_SIGHUP" 1' HUP
    trap 'terminate_tree "parent_dead" 1' USR1

    "$@" &
    child_pid=$!

    (
        while kill -0 "$parent_pid" 2>/dev/null; do
            sleep 1
        done
        echo "[LocalMLXAudioServer][wrapper] Parent PID $parent_pid exited; signalling wrapper $$" >&2
        kill -USR1 "$$" 2>/dev/null || true
    ) &
    watchdog_pid=$!

    wait "$child_pid"
    exit_code=$?

    # Server exited while parent is still alive: tear down the watchdog and any stray grandchildren.
    trap '' TERM INT HUP USR1
    if [ -n "$watchdog_pid" ]; then
        kill -TERM "$watchdog_pid" 2>/dev/null || true
    fi
    kill -TERM 0 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    exit "$exit_code"
    """#

    nonisolated private static func spawnSupervisedProcessGroup(
        wrapperArguments: [String],
        environment: [String: String],
        logFilePath: String
    ) throws -> LocalMLXAudioManagedProcess {
        var attr: posix_spawnattr_t?
        let initAttrStatus = posix_spawnattr_init(&attr)
        guard initAttrStatus == 0 else {
            throw makeSpawnError("posix_spawnattr_init", code: initAttrStatus)
        }
        defer { _ = posix_spawnattr_destroy(&attr) }

        let spawnFlags = Int16(
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT
        )
        let setFlagsStatus = posix_spawnattr_setflags(&attr, spawnFlags)
        guard setFlagsStatus == 0 else {
            throw makeSpawnError("posix_spawnattr_setflags", code: setFlagsStatus)
        }

        // pgroup == 0 creates a new process group whose PGID equals the spawned child PID.
        let setPGroupStatus = posix_spawnattr_setpgroup(&attr, 0)
        guard setPGroupStatus == 0 else {
            throw makeSpawnError("posix_spawnattr_setpgroup", code: setPGroupStatus)
        }

        var defaultSignals: sigset_t = 0
        _ = sigemptyset(&defaultSignals)
        _ = sigaddset(&defaultSignals, SIGTERM)
        _ = sigaddset(&defaultSignals, SIGINT)
        _ = sigaddset(&defaultSignals, SIGHUP)
        _ = sigaddset(&defaultSignals, SIGUSR1)
        let setSigDefStatus = posix_spawnattr_setsigdefault(&attr, &defaultSignals)
        guard setSigDefStatus == 0 else {
            throw makeSpawnError("posix_spawnattr_setsigdefault", code: setSigDefStatus)
        }

        var fileActions: posix_spawn_file_actions_t?
        let initActionsStatus = posix_spawn_file_actions_init(&fileActions)
        guard initActionsStatus == 0 else {
            throw makeSpawnError("posix_spawn_file_actions_init", code: initActionsStatus)
        }
        defer { _ = posix_spawn_file_actions_destroy(&fileActions) }

        let stdinStatus = posix_spawn_file_actions_addopen(
            &fileActions,
            STDIN_FILENO,
            "/dev/null",
            O_RDONLY,
            mode_t(0)
        )
        guard stdinStatus == 0 else {
            throw makeSpawnError("posix_spawn_file_actions_addopen(stdin)", code: stdinStatus)
        }

        let stdoutStatus = posix_spawn_file_actions_addopen(
            &fileActions,
            STDOUT_FILENO,
            logFilePath,
            O_WRONLY | O_APPEND | O_CREAT,
            mode_t(0o644)
        )
        guard stdoutStatus == 0 else {
            throw makeSpawnError("posix_spawn_file_actions_addopen(stdout)", code: stdoutStatus)
        }

        let stderrStatus = posix_spawn_file_actions_adddup2(
            &fileActions,
            STDOUT_FILENO,
            STDERR_FILENO
        )
        guard stderrStatus == 0 else {
            throw makeSpawnError("posix_spawn_file_actions_adddup2(stderr)", code: stderrStatus)
        }

        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var childPID: pid_t = 0
        let spawnStatus = withCStringArray(wrapperArguments) { cArgv in
            withCStringArray(envStrings) { cEnvp in
                Darwin.posix_spawn(&childPID, "/bin/sh", &fileActions, &attr, cArgv, cEnvp)
            }
        }
        guard spawnStatus == 0, childPID > 0 else {
            throw makeSpawnError("posix_spawn(/bin/sh)", code: spawnStatus)
        }

        return LocalMLXAudioManagedProcess(
            pid: childPID,
            pgid: childPID,
            logFilePath: logFilePath
        )
    }

    nonisolated private static func makeSpawnError(_ operation: String, code: Int32) -> LocalMLXAudioServerError {
        let detail = strerror(code).map { String(cString: $0) } ?? "errno \(code)"
        return LocalMLXAudioServerError(message: "\(operation) failed (\(code): \(detail))")
    }

    nonisolated private static func withCStringArray<R>(
        _ strings: [String],
        _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) throws -> R
    ) rethrows -> R {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer {
            for ptr in pointers {
                if let ptr {
                    free(ptr)
                }
            }
        }
        return try pointers.withUnsafeBufferPointer { buffer in
            try body(buffer.baseAddress!)
        }
    }

    // MARK: - Configuration & Preflight

    private struct ConfigurationError: Error {
        let message: String
    }

    private func readLiveConfiguration() -> Result<LocalMLXAudioServerConfiguration, ConfigurationError> {
        let explicitPython = AppBundleConfiguration.configuredLocalAudioPythonPathOverride()
        let pythonPath = AppBundleConfiguration.localAudioPythonPath(fileManager: fileManager)

        let host = AppBundleConfiguration.localAudioHost().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            return .failure(ConfigurationError(message: "Local mlx-audio host is empty. Set host to 127.0.0.1 in Settings."))
        }

        let port: Int
        if let rawPort = AppBundleConfiguration.rawLocalAudioPortOverride() {
            guard let parsed = Int(rawPort), (1...65535).contains(parsed) else {
                return .failure(ConfigurationError(
                    message: "Invalid local mlx-audio port \"\(rawPort)\". Enter a TCP port between 1 and 65535."
                ))
            }
            port = parsed
        } else {
            port = AppBundleConfiguration.localAudioPort()
        }

        let sttModelID = AppBundleConfiguration.localAudioSTTModelID()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ttsModelID = AppBundleConfiguration.localAudioTTSModelID()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return .success(LocalMLXAudioServerConfiguration(
            pythonPath: pythonPath,
            usesExplicitPythonPath: explicitPython != nil,
            host: host,
            port: port,
            sttModelID: sttModelID,
            ttsModelID: ttsModelID
        ))
    }

    private func runPreflightChecks(for config: LocalMLXAudioServerConfiguration) -> String? {
        // 1. Python executable check.
        if !fileManager.isExecutableFile(atPath: config.pythonPath) {
            if config.usesExplicitPythonPath {
                return "Python binary not found or not executable at: \(config.pythonPath). Check the Python path in Settings."
            } else {
                let candidates = AppBundleConfiguration.defaultLocalAudioPythonCandidates(fileManager: fileManager)
                return "Python binary for mlx-audio not found. Checked:\n- \(candidates.joined(separator: "\n- "))\nSet the Python path in Settings."
            }
        }

        // 2. Model IDs and Hugging Face Hub cache check (never loads models into the app process).
        var missingModelNotes: [String] = []
        let hubCacheDir = Self.huggingFaceHubCacheDirectory(fileManager: fileManager)

        if config.sttModelID.isEmpty {
            missingModelNotes.append("STT model ID is empty.")
        } else if let missingPath = Self.missingModelCachePath(
            for: config.sttModelID,
            hubCacheDirectory: hubCacheDir,
            fileManager: fileManager
        ) {
            missingModelNotes.append("STT (\(config.sttModelID)): expected \(missingPath)")
        }

        if config.ttsModelID.isEmpty {
            missingModelNotes.append("TTS model ID is empty.")
        } else if let missingPath = Self.missingModelCachePath(
            for: config.ttsModelID,
            hubCacheDirectory: hubCacheDir,
            fileManager: fileManager
        ) {
            missingModelNotes.append("TTS (\(config.ttsModelID)): expected \(missingPath)")
        }

        if !missingModelNotes.isEmpty {
            return "Local mlx-audio model(s) not found in Hugging Face cache (\(hubCacheDir.path)):\n- "
                + missingModelNotes.joined(separator: "\n- ")
        }

        return nil
    }

    private func ensureWritableDirectory(at url: URL, label: String) throws {
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw LocalMLXAudioServerError(
                message: "Could not create writable \(label) at \(url.path): \(error.localizedDescription)"
            )
        }

        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw LocalMLXAudioServerError(
                message: "Expected \(label) at \(url.path) to be a directory."
            )
        }
        guard fileManager.isWritableFile(atPath: url.path) else {
            throw LocalMLXAudioServerError(
                message: "The \(label) at \(url.path) is not writable."
            )
        }
    }

    // MARK: - Path, Cache & Log Helpers

    nonisolated static func logDirectoryURL(fileManager: FileManager = .default) -> URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("Clicky", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
    }

    nonisolated static func workingDirectoryURL(
        fileManager: FileManager = .default,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.jkneen.openclicky"
    ) -> URL {
        let resolvedBundleID = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = resolvedBundleID.isEmpty ? "com.jkneen.openclicky" : resolvedBundleID
        return fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("mlx-audio", isDirectory: true)
    }

    nonisolated static func huggingFaceHubCacheDirectory(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let hubCache = environment["HF_HUB_CACHE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hubCache.isEmpty {
            return URL(
                fileURLWithPath: AppBundleConfiguration.expandTildePreservingSymlinks(hubCache, fileManager: fileManager),
                isDirectory: true
            )
        }
        if let hfHome = environment["HF_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hfHome.isEmpty {
            return URL(
                fileURLWithPath: AppBundleConfiguration.expandTildePreservingSymlinks(hfHome, fileManager: fileManager),
                isDirectory: true
            ).appendingPathComponent("hub", isDirectory: true)
        }
        return fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache", isDirectory: true)
            .appendingPathComponent("huggingface", isDirectory: true)
            .appendingPathComponent("hub", isDirectory: true)
    }

    nonisolated static func huggingFaceCacheFolderName(for modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("models--") {
            return trimmed
        }
        return "models--" + trimmed.replacingOccurrences(of: "/", with: "--")
    }

    /// Returns `nil` if the model folder exists on disk and is non-empty; otherwise returns the missing path.
    nonisolated static func missingModelCachePath(
        for modelID: String,
        hubCacheDirectory: URL,
        fileManager: FileManager = .default
    ) -> String? {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateDirectory: URL
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            let expanded = AppBundleConfiguration.expandTildePreservingSymlinks(trimmed, fileManager: fileManager)
            candidateDirectory = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            let folderName = huggingFaceCacheFolderName(for: trimmed)
            candidateDirectory = hubCacheDirectory.appendingPathComponent(folderName, isDirectory: true)
        }

        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: candidateDirectory.path, isDirectory: &isDir),
              isDir.boolValue else {
            return candidateDirectory.path
        }

        let entries = (try? fileManager.contentsOfDirectory(atPath: candidateDirectory.path)) ?? []
        if entries.isEmpty {
            return "\(candidateDirectory.path) (directory is empty)"
        }
        return nil
    }

    /// Returns the last `maxLines` lines of the newest log file in `logDirectoryURL(fileManager:)`,
    /// or an empty string when no log file exists.
    nonisolated static func recentLogTail(maxLines: Int = 12) -> String {
        guard maxLines > 0 else { return "" }
        let fileManager = FileManager.default
        let directoryURL = logDirectoryURL(fileManager: fileManager)
        guard let latestLogURL = mostRecentLogFileURL(in: directoryURL, fileManager: fileManager) else {
            return ""
        }
        let tail = readLastLogLines(from: latestLogURL, maxLines: maxLines)
        return tail == "(log file is empty)" ? "" : tail
    }

    private func currentOrRecentLogTail(maxLines: Int = 12) -> String {
        guard maxLines > 0 else { return "" }
        if let currentLogFileURL {
            let tail = Self.readLastLogLines(from: currentLogFileURL, maxLines: maxLines)
            if tail != "(log file is empty)" {
                return tail
            }
        }
        return Self.recentLogTail(maxLines: maxLines)
    }

    nonisolated private static func mostRecentLogFileURL(
        in directoryURL: URL,
        fileManager: FileManager
    ) -> URL? {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let matching = files.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix("mlx-audio-") && name.hasSuffix(".log")
        }
        return matching.max { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhsDate < rhsDate
        }
    }

    nonisolated private static func makeLogFilename(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "mlx-audio-\(formatter.string(from: date)).log"
    }

    nonisolated private static func makeLogHeader(
        commandLine: String,
        workingDirectoryPath: String,
        logDirectoryPath: String,
        logFilePath: String,
        parentPID: pid_t
    ) -> String {
        let isoTimestamp = ISO8601DateFormatter().string(from: Date())
        return """
        === OpenClicky local mlx-audio server ===
        Timestamp: \(isoTimestamp)
        Parent PID: \(parentPID)
        Working directory: \(workingDirectoryPath)
        Log directory: \(logDirectoryPath)
        Log file: \(logFilePath)
        Command: \(commandLine)
        =========================================

        """
    }

    nonisolated private static func formatShellCommand(
        executablePath: String,
        arguments: [String]
    ) -> String {
        ([executablePath] + arguments).map { arg in
            if arg.rangeOfCharacter(from: .whitespacesAndNewlines) != nil || arg.contains("\"") || arg.contains("'") {
                let escaped = arg.replacingOccurrences(of: "'", with: "'\\''")
                return "'\(escaped)'"
            }
            return arg
        }.joined(separator: " ")
    }

    nonisolated private static func makeChildEnvironment(pythonPath: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"

        let venvBin = URL(fileURLWithPath: pythonPath).deletingLastPathComponent().path
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var pathParts = existingPath.split(separator: ":").map(String.init)
        for prefix in ["/usr/local/bin", "/opt/homebrew/bin", venvBin] {
            if !pathParts.contains(prefix) {
                pathParts.insert(prefix, at: 0)
            }
        }
        env["PATH"] = pathParts.joined(separator: ":")
        return env
    }

    nonisolated private static func readLastLogLines(from url: URL, maxLines: Int) -> String {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return "(log file is empty)"
        }
        let rawText = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        var lines = rawText.components(separatedBy: .newlines)
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        guard !lines.isEmpty else { return "(log file is empty)" }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    nonisolated private static func formatEarlyExitMessage(
        exitStatus: Int32,
        exitReason: Process.TerminationReason,
        logFilePath: String,
        tail: String
    ) -> String {
        let reasonText = exitReason == .uncaughtSignal ? "signal \(exitStatus)" : "exit code \(exitStatus)"
        let portHint = (tail.contains("Address already in use") || tail.contains("Errno 48"))
            ? " The port appears to already be in use by another process."
            : ""
        return """
        mlx-audio server exited unexpectedly (\(reasonText)).\(portHint)
        Log: \(logFilePath)

        Last log lines:
        \(tail)
        """
    }

    // MARK: - HTTP & Port Probing

    nonisolated private static func probeServer(
        modelsURL: URL,
        host: String,
        port: Int,
        session: URLSession
    ) async -> LocalMLXAudioProbeResult {
        var request = URLRequest(url: modelsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.0
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return .portUsedByOtherService(
                    "Port \(port) on \(host) returned a non-HTTP response (not mlx-audio)."
                )
            }

            if httpResponse.statusCode == 200, looksLikeMLXAudioModelsPayload(data) {
                return .mlxAudioRunning
            }

            let snippet = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(160) ?? ""
            let snippetDetail = snippet.isEmpty ? "" : " Response: \(snippet)"
            return .portUsedByOtherService(
                "Port \(port) on \(host) is already in use by another service (GET \(modelsURL.absoluteString) returned HTTP \(httpResponse.statusCode), not mlx-audio).\(snippetDetail)"
            )
        } catch {
            if Task.isCancelled {
                return .nothingListening
            }

            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCannotConnectToHost {
                return .nothingListening
            }

            // Distinguish "nothing listening" from "non-HTTP or unresponsive process bound to this port".
            if isTCPPortAcceptingConnections(host: host, port: port, timeoutMilliseconds: 400) {
                return .portUsedByOtherService(
                    "Port \(port) on \(host) is already in use by another process that did not answer GET /v1/models as mlx-audio (\(error.localizedDescription))."
                )
            }

            return .nothingListening
        }
    }

    nonisolated private static func looksLikeMLXAudioModelsPayload(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            return false
        }
        if let dict = object as? [String: Any] {
            if dict["data"] is [Any] { return true }
            if let objectType = dict["object"] as? String, objectType.lowercased() == "list" {
                return true
            }
            if dict["models"] is [Any] { return true }
            return false
        }
        if object is [Any] {
            return true
        }
        return false
    }

    nonisolated private static func isTCPPortAcceptingConnections(
        host: String,
        port: Int,
        timeoutMilliseconds: Int32
    ) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var resultPointer: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &resultPointer) == 0,
              let firstResult = resultPointer else {
            return false
        }
        defer { freeaddrinfo(firstResult) }

        var cursor: UnsafeMutablePointer<addrinfo>? = firstResult
        while let info = cursor {
            defer { cursor = info.pointee.ai_next }

            let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }

            let existingFlags = fcntl(fd, F_GETFL, 0)
            if existingFlags >= 0 {
                _ = fcntl(fd, F_SETFL, existingFlags | O_NONBLOCK)
            }

            let connectResult = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if connectResult == 0 {
                return true
            }
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pollResult = Darwin.poll(&pfd, 1, timeoutMilliseconds)
                if pollResult > 0 {
                    var socketError: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 && socketError == 0 {
                        return true
                    }
                }
            }
        }
        return false
    }
}

nonisolated struct LocalMLXAudioServerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
