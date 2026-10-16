import Foundation
import Observation

struct LogLine: Identifiable, Sendable {
    var id: Int
    var stream: ScriptProcess.Stream
    var text: String
}

@MainActor @Observable
final class Job: Identifiable {
    enum Kind: String, Sendable {
        /// A native release build. Exclusive: nothing else runs alongside it.
        case build
        /// An OTA publish. Runs only while no build is running; one per project.
        case ota
        /// A `--dry-run`. Read-only, so it starts immediately.
        case preview
    }

    enum Status: String {
        case queued, running, cancelling, succeeded, failed, cancelled

        var isActive: Bool { self == .queued || self == .running || self == .cancelling }
        var isRunning: Bool { self == .running || self == .cancelling }
    }

    let id = UUID()
    let project: ProjectRef
    let kind: Kind
    let title: String
    let script: String
    let args: [String]
    let extraEnv: [String: String]

    var status: Status = .queued
    let queuedAt = Date()
    var startedAt: Date?
    var endedAt: Date?
    var lines: [LogLine] = []
    var resultData: Data?
    var failure: String?
    var logFile: URL?

    @ObservationIgnored var process: ScriptProcess?
    @ObservationIgnored var environment: JobEnvironment?
    @ObservationIgnored private var logHandle: FileHandle?

    init(project: ProjectRef, kind: Kind, title: String, script: String, args: [String], extraEnv: [String: String] = [:]) {
        self.project = project
        self.kind = kind
        self.title = title
        self.script = script
        self.args = args
        self.extraEnv = extraEnv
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

    var fullLog: String { lines.map(\.text).joined(separator: "\n") }

    func openLog() {
        let dir = URL.applicationSupportDirectory.appending(path: "Harbor/Logs", directoryHint: .isDirectory)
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
        lines.append(LogLine(id: lines.count, stream: stream, text: text))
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
        case .running:
            job.status = .cancelling
            job.append(.stderr, "── Cancelling: SIGTERM to the process group ──")
            job.process?.terminate()
        default:
            break
        }
    }

    func clearFinished() {
        jobs.removeAll { !$0.status.isActive }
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
            case .preview:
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
        schedule()
    }
}
