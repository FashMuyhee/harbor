import Foundation
import Observation

struct LogLine: Identifiable, Sendable {
    var id: Int
    var stream: ScriptProcess.Stream
    var text: String
}

@MainActor @Observable
final class Job: Identifiable {
    enum Kind: String, Codable, Sendable {
        /// A native release build. Exclusive: nothing else runs alongside it.
        case build
        /// An OTA publish. Runs only while no build is running; one per project.
        case ota
        /// A `--dry-run`. Read-only, so it starts immediately.
        case preview
        /// Runs in the app itself (store API calls), not as a script; starts immediately.
        case store
    }

    enum Status: String, Codable {
        case queued, running, cancelling, succeeded, failed, cancelled

        var isActive: Bool { self == .queued || self == .running || self == .cancelling }
        var isRunning: Bool { self == .running || self == .cancelling }
    }

    let id: UUID
    let project: ProjectRef
    let kind: Kind
    let title: String
    let script: String
    let args: [String]
    let extraEnv: [String: String]

    var status: Status = .queued
    let queuedAt: Date
    var startedAt: Date?
    var endedAt: Date?
    /// The tail of the log kept in memory; the log file has all of it.
    var lines: [LogLine] = []
    @ObservationIgnored private var nextLineID = 0
    var resultData: Data?
    var failure: String?
    var logFile: URL?
    /// Restored from history: the log is read back from `logFile` on demand.
    private(set) var isRestored = false
    /// The job this one retries, if any.
    private(set) var retryOf: UUID?
    /// Ran with extra environment (not kept in history), so a restored copy
    /// can't be retried faithfully.
    private let needsEnv: Bool

    @ObservationIgnored var process: ScriptProcess?
    /// For `.store` jobs: the in-app work, cancelled by Cancel.
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var environment: JobEnvironment?
    /// Runs once if the job succeeds, e.g. Release's store upload after the
    /// build. Not kept in history: a relaunch mid-build drops it.
    @ObservationIgnored var onSuccess: (@MainActor (Job) -> Void)?
    /// For `.store` jobs: the in-app work, kept so Retry can run it again.
    @ObservationIgnored var work: (@MainActor (_ log: @escaping @MainActor (String) -> Void) async throws -> Void)?
    @ObservationIgnored private var logHandle: FileHandle?

    init(project: ProjectRef, kind: Kind, title: String, script: String, args: [String], extraEnv: [String: String] = [:]) {
        self.id = UUID()
        self.queuedAt = .now
        self.project = project
        self.kind = kind
        self.title = title
        self.script = script
        self.args = args
        self.extraEnv = extraEnv
        self.needsEnv = !extraEnv.isEmpty
    }

    /// Failed or cancelled, and everything it needs to run again is still here:
    /// a restored job has lost its environment and, for store jobs, its work.
    var canRetry: Bool {
        guard status == .failed || status == .cancelled else { return false }
        return kind == .store ? work != nil : !(isRestored && needsEnv)
    }

    /// A fresh queued copy of this job, with the same command, environment
    /// and follow-up.
    func retryCopy() -> Job {
        let copy = Job(project: project, kind: kind, title: title, script: script, args: args, extraEnv: extraEnv)
        copy.retryOf = id
        copy.onSuccess = onSuccess
        copy.work = work
        return copy
    }

    var commandLine: String { Shell.command(script, args) }

    var duration: TimeInterval? {
        guard let startedAt else { return nil }
        return (endedAt ?? .now).timeIntervalSince(startedAt)
    }

    var releaseResult: ReleaseResult? {
        resultData.flatMap { try? JSONDecoder().decode(ReleaseResult.self, from: $0) }
    }

    var otaResult: OTAResult? {
        resultData.flatMap { try? JSONDecoder().decode(OTAResult.self, from: $0) }
    }

    var promoteResult: PromoteResult? {
        resultData.flatMap { try? JSONDecoder().decode(PromoteResult.self, from: $0) }
    }

    var prettyResult: String? {
        guard let resultData,
              let object = try? JSONSerialization.jsonObject(with: resultData),
              let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        return String(decoding: pretty, as: UTF8.self)
    }

    var fullLog: String {
        // Restored or trimmed jobs only hold a tail; the file is the whole log.
        if isRestored || nextLineID > lines.count, let logFile, let text = try? String(contentsOf: logFile, encoding: .utf8) { return text }
        return lines.map(\.text).joined(separator: "\n")
    }

    // MARK: History

    /// What survives a relaunch. Secrets never reach it: `extraEnv` isn't
    /// stored, and the log file is already redacted.
    struct Record: Codable {
        var id: UUID
        var project: ProjectRef
        var kind: Kind
        var title: String
        var script: String
        var args: [String]
        var status: Status
        var queuedAt: Date
        var startedAt: Date?
        var endedAt: Date?
        var resultData: Data?
        var failure: String?
        var logFile: URL?
        var retryOf: UUID?
        var needsEnv: Bool?
    }

    var record: Record {
        Record(id: id, project: project, kind: kind, title: title, script: script, args: args, status: status,
               queuedAt: queuedAt, startedAt: startedAt, endedAt: endedAt, resultData: resultData,
               failure: failure, logFile: logFile, retryOf: retryOf, needsEnv: needsEnv)
    }

    init(record r: Record) {
        id = r.id
        project = r.project
        kind = r.kind
        title = r.title
        script = r.script
        args = r.args
        extraEnv = [:]
        queuedAt = r.queuedAt
        startedAt = r.startedAt
        endedAt = r.endedAt
        resultData = r.resultData
        failure = r.failure
        logFile = r.logFile
        retryOf = r.retryOf
        needsEnv = r.needsEnv ?? false
        isRestored = true
        if r.status.isActive {
            // Harbor quit while it was queued or running.
            status = r.status == .queued ? .cancelled : .failed
            failure = r.status == .queued ? "Harbor quit before it started" : "Harbor quit while it was running"
            endedAt = endedAt ?? startedAt ?? queuedAt
        } else {
            status = r.status
        }
    }

    static let maxLinesInMemory = 20_000

    /// Reads a restored job's log back from disk (the last 20,000 lines).
    func loadLogIfNeeded() {
        guard isRestored, lines.isEmpty, let logFile else { return }
        guard let text = try? String(contentsOf: logFile, encoding: .utf8) else {
            lines = [LogLine(id: 0, stream: .stderr, text: "── The log file is gone: \(logFile.path) ──")]
            return
        }
        lines = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(Self.maxLinesInMemory).enumerated()
            .map { LogLine(id: $0.offset, stream: .stdout, text: String($0.element)) }
        if lines.last?.text.isEmpty == true { lines.removeLast() }
    }

    static var logDirectory = URL.applicationSupportDirectory.appending(path: "Harbor/Logs", directoryHint: .isDirectory)

    func openLog() {
        let dir = Self.logDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = queuedAt.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let url = dir.appending(path: "\(stamp)-\(project.name)-\(kind.rawValue).log".replacingOccurrences(of: " ", with: "-"))
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        logFile = url
        logHandle = try? FileHandle(forWritingTo: url)
    }

    func closeLog() {
        try? logHandle?.close()
        logHandle = nil
    }

    func append(_ stream: ScriptProcess.Stream, _ raw: String) {
        let clean = raw.replacing(/\x1B\[[0-9;?]*[ -\/]*[@-~]/, with: "")
        let text = environment?.redactor.apply(clean) ?? clean
        if text.hasPrefix("RESULT_JSON:") {
            resultData = Data(text.dropFirst("RESULT_JSON:".count).utf8)
        }
        lines.append(LogLine(id: nextLineID, stream: stream, text: text))
        nextLineID += 1
        // A verbose native build can print hundreds of thousands of lines.
        if lines.count > Self.maxLinesInMemory + 5_000 { lines.removeFirst(lines.count - Self.maxLinesInMemory) }
        logHandle?.write(Data((text + "\n").utf8))
    }
}

/// Collects lines from the reader threads and hands them to the main actor in
/// batches, so a chatty gradle build doesn't flood the UI with one hop per line.
private final class LineSink: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(ScriptProcess.Stream, String)] = []
    private var scheduled = false
    private let deliver: @MainActor ([(ScriptProcess.Stream, String)]) -> Void

    init(deliver: @escaping @MainActor ([(ScriptProcess.Stream, String)]) -> Void) {
        self.deliver = deliver
    }

    func push(_ stream: ScriptProcess.Stream, _ line: String) {
        let schedule = lock.withLock {
            pending.append((stream, line))
            defer { scheduled = true }
            return !scheduled
        }
        if schedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { self.drain() } }
        }
    }

    @MainActor func drain() {
        let batch = lock.withLock {
            defer { pending.removeAll(); scheduled = false }
            return pending
        }
        if !batch.isEmpty { deliver(batch) }
    }
}

@MainActor @Observable
final class JobQueue {
    private(set) var jobs: [Job] = []
    @ObservationIgnored var onFinish: ((Job) -> Void)?

    /// Finished jobs kept in the history file; the oldest are dropped first.
    static let historyLimit = 200
    @ObservationIgnored private let historyURL: URL?

    /// `historyURL: nil` keeps the queue in memory only.
    init(historyURL: URL? = URL.applicationSupportDirectory.appending(path: "Harbor/jobs.json")) {
        self.historyURL = historyURL
        loadHistory()
    }

    private func loadHistory() {
        guard let historyURL, let data = try? Data(contentsOf: historyURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let records = try? decoder.decode([Job.Record].self, from: data) else { return }
        jobs = records.map(Job.init(record:))
        if records.contains(where: \.status.isActive) { saveHistory() }
    }

    func saveHistory() {
        guard let historyURL else { return }
        let finished = jobs.filter { !$0.status.isActive }
        let excess = finished.count - Self.historyLimit
        if excess > 0 {
            let dropped = Set(finished.prefix(excess).map(\.id))
            jobs.removeAll { dropped.contains($0.id) }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(jobs.map(\.record)) else { return }
        try? FileManager.default.createDirectory(at: historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: historyURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: historyURL.path)
    }

    var activeCount: Int { jobs.filter(\.status.isActive).count }

    func job(id: UUID?) -> Job? { id.flatMap { id in jobs.first { $0.id == id } } }

    func hasActiveJob(for projectID: UUID, kinds: Set<Job.Kind> = [.build, .ota]) -> Bool {
        jobs.contains { $0.project.id == projectID && kinds.contains($0.kind) && $0.status.isActive }
    }

    @discardableResult
    func enqueue(_ job: Job) -> Job {
        jobs.append(job)
        schedule()
        return job
    }

    func cancel(_ job: Job) {
        switch job.status {
        case .queued:
            job.status = .cancelled
            job.endedAt = .now
            schedule()
        case .running where job.kind == .store:
            job.status = .cancelling
            job.append(.stderr, "── Cancelling ──")
            job.task?.cancel()
        case .running:
            job.status = .cancelling
            job.append(.stderr, "── Cancelling: SIGTERM to the process group ──")
            job.process?.terminate()
        default:
            break
        }
    }

    /// Queues a copy of a failed or cancelled job; it waits its turn like any other.
    @discardableResult
    func retry(_ job: Job) -> Job? {
        guard job.canRetry else { return nil }
        let copy = job.retryCopy()
        if copy.kind == .store, let work = copy.work {
            return startInApp(copy, work: work)
        }
        return enqueue(copy)
    }

    func clearFinished() {
        jobs.removeAll { !$0.status.isActive }
        saveHistory()
    }

    func remove(_ job: Job) {
        guard !job.status.isActive else { return }
        jobs.removeAll { $0.id == job.id }
        saveHistory()
    }

    /// Cancels everything, e.g. when Harbor quits: queued jobs at once, running
    /// ones by SIGTERM to their process group.
    func cancelAll() {
        for job in jobs where job.status.isActive { cancel(job) }
    }

    /// Waits up to `timeout` for running jobs to exit after `cancelAll()`.
    func waitForRunningJobs(timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while jobs.contains(where: \.status.isRunning), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// FIFO. A build needs the machine to itself; an OTA needs no build running
    /// and no other OTA for the same project. Once a build/OTA has to wait, the
    /// ones queued behind it wait too, so a release can't be starved by OTAs.
    /// Previews are read-only and always start straight away.
    private func schedule() {
        var buildRunning = jobs.contains { $0.kind == .build && $0.status.isRunning }
        var otaProjects = Set(jobs.filter { $0.kind == .ota && $0.status.isRunning }.map(\.project.id))
        var waiting = false
        for job in jobs where job.status == .queued {
            switch job.kind {
            case .preview, .store:
                start(job)
            case .build:
                if !waiting && !buildRunning && otaProjects.isEmpty {
                    start(job)
                    buildRunning = true
                } else {
                    waiting = true
                }
            case .ota:
                if !waiting && !buildRunning && !otaProjects.contains(job.project.id) {
                    start(job)
                    otaProjects.insert(job.project.id)
                } else {
                    waiting = true
                }
            }
        }
        // Every status change passes through here.
        saveHistory()
    }

    /// Runs `work` in the app as a job with a log and history, alongside
    /// anything else (store API calls don't touch the repo or the build).
    @discardableResult
    func runInApp(project: ProjectRef, title: String, summary: [String],
                  work: @escaping @MainActor (_ log: @escaping @MainActor (String) -> Void) async throws -> Void) -> Job {
        startInApp(Job(project: project, kind: .store, title: title, script: "harbor", args: summary), work: work)
    }

    private func startInApp(_ job: Job, work: @escaping @MainActor (_ log: @escaping @MainActor (String) -> Void) async throws -> Void) -> Job {
        job.work = work
        job.status = .running
        job.startedAt = .now
        jobs.append(job)
        job.openLog()
        if job.retryOf != nil { job.append(.stderr, "── Retry ──") }
        saveHistory()
        job.task = Task { [weak self] in
            do {
                try await work { line in job.append(.stdout, line) }
                try Task.checkCancellation()
                self?.finishInApp(job, failure: nil)
            } catch is CancellationError {
                self?.finishInApp(job, failure: nil)
            } catch {
                job.append(.stderr, "✗ \(error.localizedDescription)")
                self?.finishInApp(job, failure: error.localizedDescription)
            }
        }
        return job
    }

    private func finishInApp(_ job: Job, failure: String?) {
        job.task = nil
        job.endedAt = .now
        if job.status == .cancelling {
            job.status = .cancelled
        } else {
            job.status = failure == nil ? .succeeded : .failed
            job.failure = failure
        }
        job.append(.stderr, "── \(job.status.rawValue.capitalized) after \(Fmt.duration(job.duration ?? 0)) ──")
        job.closeLog()
        // Kept on a failure so Retry can run it again.
        if job.status == .succeeded { job.work = nil }
        onFinish?(job)
        saveHistory()
    }

    private func start(_ job: Job) {
        job.status = .running
        job.startedAt = .now
        job.openLog()
        do {
            job.environment = try JobEnvironment.prepare(projectID: job.project.id, extra: job.extraEnv)
        } catch {
            job.append(.stderr, "Couldn't prepare the environment: \(error.localizedDescription)")
            finish(job, failure: error.localizedDescription)
            return
        }
        if job.retryOf != nil { job.append(.stderr, "── Retry ──") }
        job.append(.stderr, "$ cd \(job.project.repoPath)")
        job.append(.stderr, "$ \(job.commandLine)")

        let sink = LineSink { [weak job] batch in
            guard let job else { return }
            for (stream, line) in batch { job.append(stream, line) }
        }
        do {
            job.process = try ScriptProcess.launch(
                command: job.commandLine,
                directory: job.project.repoPath,
                environment: job.environment?.variables ?? [:],
                onLine: { stream, line in sink.push(stream, line) },
                onExit: { termination in
                    Task { @MainActor in
                        sink.drain()
                        self.finish(job, termination: termination)
                    }
                })
        } catch {
            finish(job, failure: "Couldn't start /bin/zsh: \(error.localizedDescription)")
        }
    }

    private func finish(_ job: Job, termination: ScriptProcess.Termination? = nil, failure: String? = nil) {
        job.process = nil
        job.environment?.cleanup()
        job.endedAt = .now
        if job.status == .cancelling {
            job.status = .cancelled
        } else if let termination, termination.succeeded {
            job.status = .succeeded
        } else {
            job.status = .failed
            job.failure = failure ?? termination?.description
        }
        job.append(.stderr, "── \(job.status.rawValue.capitalized)\(job.failure.map { " (\($0))" } ?? "") after \(Fmt.duration(job.duration ?? 0)) ──")
        job.closeLog()
        onFinish?(job)
        // Kept on a failure so Retry carries it to the copy.
        if job.status == .succeeded {
            job.onSuccess?(job)
            job.onSuccess = nil
        }
        schedule()
    }
}
