import AppKit
import SwiftUI

struct JobsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HSplitView {
            List(selection: $model.selectedJobID) {
                let active = model.jobs.jobs.reversed().filter(\.status.isActive)
                let finished = model.jobs.jobs.reversed().filter { !$0.status.isActive }
                if !active.isEmpty {
                    Section("Running and queued") { rows(active) }
                }
                if !finished.isEmpty {
                    Section("History") { rows(finished) }
                }
            }
            .frame(minWidth: 280, idealWidth: 320, maxWidth: 440)
            .overlay {
                if model.jobs.jobs.isEmpty {
                    ContentUnavailableView("No jobs yet", systemImage: "terminal",
                                           description: Text("Previews, releases, uploads and OTAs show up here, with their live logs."))
                }
            }

            Group {
                if let job = model.jobs.job(id: model.selectedJobID) {
                    JobDetailView(job: job)
                } else {
                    ContentUnavailableView("Select a job", systemImage: "sidebar.left",
                                           description: Text("Pick a job on the left to see its log."))
                }
            }
            .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDeleteCommand {
            if let job = model.jobs.job(id: model.selectedJobID) { model.jobs.remove(job) }
        }
        .navigationTitle("Jobs")
        .toolbar {
            ToolbarItem {
                Button("Clear Finished", systemImage: "trash") {
                    model.jobs.clearFinished()
                    model.toasts.show(.neutral, "Finished jobs cleared", message: "Their log files stay on disk.")
                }
                .disabled(model.jobs.jobs.allSatisfy(\.status.isActive))
                .help("Remove finished jobs from the history (their log files stay on disk)")
            }
        }
    }

    private func rows(_ jobs: [Job]) -> some View {
        ForEach(jobs) { job in
            JobRow(job: job).tag(job.id)
                .contextMenu {
                    if job.status.isActive {
                        Button("Cancel", role: .destructive) { model.jobs.cancel(job) }
                    } else {
                        if job.canRetry {
                            Button("Retry") { model.retry(job) }
                        }
                        Button("Remove from History") { model.jobs.remove(job) }
                    }
                }
        }
    }
}

extension Job.Kind {
    var systemImage: String {
        switch self {
        case .build: "hammer"
        case .ota: "bolt"
        case .preview: "eye"
        case .store: "storefront"
        }
    }

    var label: String {
        switch self {
        case .build: "Build"
        case .ota: "OTA"
        case .preview: "Preview"
        case .store: "Store"
        }
    }
}

extension Job.Status {
    var tone: Tone {
        switch self {
        case .queued, .cancelled: .neutral
        case .running, .cancelling: .info
        case .succeeded: .success
        case .failed: .danger
        }
    }
}

struct JobRow: View {
    let job: Job

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                IconBadge(systemImage: job.kind.systemImage, tone: job.status == .failed ? .danger : .accent, size: 28)
                JobStatusIcon(status: job.status)
                    .font(.system(size: 11))
                    .background(Circle().fill(.background).padding(-1.5))
                    .offset(x: 4, y: 4)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(job.title).font(.geist(.callout, .medium)).lineLimit(1)
                Text("\(job.project.name) · \(job.kind.label)").font(.geist(.caption)).foregroundStyle(.secondary)
            }
            Spacer()
            JobDurationText(job: job, placeholder: "queued").font(.code(.caption2)).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .help(job.failure ?? job.commandLine)
    }
}

struct JobStatusIcon: View {
    let status: Job.Status

    var body: some View {
        switch status {
        case .queued: Image(systemName: "clock.fill").foregroundStyle(.secondary).help("Queued: waiting its turn")
        case .running, .cancelling: ProgressView().controlSize(.mini).help(status == .cancelling ? "Cancelling…" : "Running")
        case .succeeded: Image(systemName: "checkmark.circle.fill").foregroundStyle(Tone.success.color).help("Succeeded")
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Tone.danger.color).help("Failed")
        case .cancelled: Image(systemName: "stop.circle.fill").foregroundStyle(.secondary).help("Cancelled")
        }
    }
}

struct JobDetailView: View {
    @Environment(AppModel.self) private var model
    let job: Job

    /// The app tab that started this job, while the app is still in Harbor.
    private var originTab: ProjectTab? {
        guard model.project(job.project.id) != nil else { return nil }
        switch job.script {
        case "scripts/ota.sh": return .ota
        case "scripts/release.sh": return .release
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                // Side by side when there's room; actions drop below the title in a narrow window.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 12) {
                        heading
                        Spacer(minLength: 12)
                        actions
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        heading
                        HStack(spacing: 8) { actions }
                    }
                }
                Text("$ " + job.commandLine).font(.code(.caption)).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: Radius.small, style: .continuous))
                HStack(spacing: 16) {
                    if let started = job.startedAt {
                        Label("Started \(started.formatted(Calendar.current.isDateInToday(started) ? .dateTime.hour().minute().second() : .dateTime.month().day().hour().minute()))",
                              systemImage: "clock")
                    } else {
                        Label("Queued \(job.queuedAt.formatted(.dateTime.hour().minute()))", systemImage: "clock")
                    }
                    Label { JobDurationText(job: job, placeholder: "—") } icon: { Image(systemName: "timer") }
                }
                .font(.geist(.caption))
                .foregroundStyle(.secondary)
                if let failure = job.failure {
                    Notice(.danger, "This job failed", message: failure) {
                        if job.canRetry {
                            Button("Retry", systemImage: "arrow.clockwise") { model.retry(job) }
                                .help("Run this job again with the same settings")
                        }
                    }
                }
                if let result = job.prettyResult {
                    DisclosureGroup("Result") {
                        ScrollView {
                            Text(result).font(.code(.caption)).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                        }
                        .frame(maxHeight: 240)
                        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: Radius.small, style: .continuous))
                    }
                    .font(.geist(.callout, .medium))
                }
            }
            .padding(18)
            Divider()
            LogView(job: job)
        }
        .task(id: job.id) { job.loadLogIfNeeded() }
    }

    private var heading: some View {
        HStack(alignment: .center, spacing: 12) {
            IconBadge(systemImage: job.kind.systemImage, tone: job.status.tone == .neutral ? .accent : job.status.tone, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title).font(.geist(.title3)).lineLimit(2)
                HStack(spacing: 6) {
                    Chip(text: job.status.rawValue.capitalized, tone: job.status.tone)
                    Chip(text: job.kind.label, systemImage: job.kind.systemImage)
                    Text(job.project.name).font(.geist(.caption)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if let tab = originTab {
            Button("Back to \(tab == .ota ? "OTA" : tab.rawValue)", systemImage: "chevron.backward") {
                model.showProject(job.project.id, tab: tab)
            }
            .help("Back to the \(job.project.name) form this job came from")
        }
        if job.status.isActive {
            Button("Cancel", systemImage: "stop.fill", role: .destructive) { model.jobs.cancel(job) }
                .disabled(job.status == .cancelling)
                .help("Stop this job and every process it started")
        } else if job.canRetry {
            Button("Retry", systemImage: "arrow.clockwise") { model.retry(job) }
                .help("Run this job again with the same settings")
        }
        IconButton("Copy Log", systemImage: "doc.on.doc", help: "Copy the whole log") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(job.fullLog, forType: .string)
            model.toasts.show(.success, "Log copied", message: "\(job.fullLog.split(separator: "\n").count) lines")
        }
        if let file = job.logFile {
            IconButton("Show Log File", systemImage: "folder", help: "Show the log file in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            }
        }
    }
}

struct LogView: View {
    let job: Job
    @State private var follow = true
    /// Long lines wrap to the pane's width; off, they scroll sideways.
    @AppStorage("jobLogWrap") private var wrap = true

    var body: some View {
        // Follow by anchoring to the bottom as the log grows. scrollTo(_:)
        // would also scroll any Form this log sits in.
        ScrollView(wrap ? .vertical : [.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(job.lines) { line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .foregroundStyle(color(for: line.text))
                        .fixedSize(horizontal: !wrap, vertical: true)
                        .frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
                }
            }
            .font(.geist(size: 11.5, mono: true))
            .textSelection(.enabled)
            .padding(10)
        }
        .defaultScrollAnchor(.bottomLeading, for: .initialOffset)
        .defaultScrollAnchor(follow ? .bottomLeading : nil, for: .sizeChanges)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 6) {
                Toggle(isOn: $wrap) { Label("Wrap", systemImage: "text.word.spacing") }
                    .help(wrap ? "Wrapping long lines. Click to scroll them sideways instead" : "Click to wrap long lines to the window")
                Toggle(isOn: $follow) { Label("Follow", systemImage: "arrow.down.to.line") }
                    .help(follow ? "Following new lines. Click to stop scrolling with the log" : "Click to keep the newest lines in view")
            }
            .toggleStyle(.button).controlSize(.small).padding(8)
        }
    }

    private func color(for text: String) -> Color {
        // Before the "error" check: a passing result still carries "error":null.
        if text.hasPrefix("RESULT_JSON:") { return Self.resultIsOK(text) ? Tone.success.color : Tone.danger.color }
        if text.hasPrefix("✗") || Self.mentionsError(text) { return Tone.danger.color }
        if text.hasPrefix("✓") { return Tone.success.color }
        if text.hasPrefix("!") || text.hasPrefix("── ") { return Tone.warning.color }
        if text.hasPrefix("$ ") || text.hasPrefix("+ ") { return Tone.info.color }
        return .primary
    }

    private static func resultIsOK(_ line: String) -> Bool {
        let json = Data(line.dropFirst("RESULT_JSON:".count).utf8)
        return ((try? JSONSerialization.jsonObject(with: json)) as? [String: Any])?["ok"] as? Bool ?? false
    }

    /// "error" as a word, not in "no errors", "0 errors" or "errorRecovery".
    private static func mentionsError(_ text: String) -> Bool {
        let lower = text.lowercased()
        guard lower.contains("error") else { return false }
        if lower.contains("no error") || lower.contains("0 error") || lower.contains("without error") { return false }
        return lower.range(of: #"\berror(s|ed)?\b"#, options: .regularExpression) != nil
    }
}

/// A job's elapsed time. Only a running job ticks: finished rows in a long
/// history would otherwise redraw every second for nothing.
struct JobDurationText: View {
    let job: Job
    let placeholder: String

    var body: some View {
        if job.status.isRunning {
            TimelineView(.periodic(from: .now, by: 1)) { _ in label }
        } else {
            label
        }
    }

    private var label: Text { Text(job.duration.map(Fmt.duration) ?? placeholder) }
}
