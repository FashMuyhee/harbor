import AppKit
import SwiftUI

struct JobsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HSplitView {
            List(selection: $model.selectedJobID) {
                ForEach(model.jobs.jobs.reversed()) { job in
                    JobRow(job: job).tag(job.id)
                        .contextMenu {
                            if job.status.isActive {
                                Button("Cancel", role: .destructive) { model.jobs.cancel(job) }
                            } else {
                                Button("Remove from History") { model.jobs.remove(job) }
                            }
                        }
                }
            }
            .frame(minWidth: 260, idealWidth: 300, maxWidth: 420)
            .overlay {
                if model.jobs.jobs.isEmpty {
                    ContentUnavailableView("No jobs", systemImage: "tray", description: Text("Previews, releases and OTAs show up here."))
                }
            }

            Group {
                if let job = model.jobs.job(id: model.selectedJobID) {
                    JobDetailView(job: job)
                } else {
                    ContentUnavailableView("Select a job", systemImage: "list.bullet.rectangle")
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
                Button("Clear Finished", systemImage: "trash") { model.jobs.clearFinished() }
                    .disabled(model.jobs.jobs.allSatisfy(\.status.isActive))
                    .help("Remove finished jobs from the history (their log files stay on disk)")
            }
        }
    }
}

struct JobRow: View {
    let job: Job

    var body: some View {
        HStack(spacing: 10) {
            JobStatusIcon(status: job.status)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.title).lineLimit(1)
                Text("\(job.project.name) · \(job.kind.rawValue)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(job.duration.map(Fmt.duration) ?? "queued").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct JobStatusIcon: View {
    let status: Job.Status

    var body: some View {
        switch status {
        case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
        case .running, .cancelling: ProgressView().controlSize(.small)
        case .succeeded: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .cancelled: Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }
}

struct JobDetailView: View {
    @Environment(AppModel.self) private var model
    let job: Job

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    JobStatusIcon(status: job.status)
                    Text(job.title).font(.title3.weight(.semibold))
                    Spacer()
                    if job.status.isActive {
                        Button("Cancel", systemImage: "stop.fill", role: .destructive) { model.jobs.cancel(job) }
                            .disabled(job.status == .cancelling)
                    }
                    Button("Copy Log", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(job.fullLog, forType: .string)
                    }
                    if let file = job.logFile {
                        Button("Show Log File", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    }
                }
                Text(job.commandLine).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
                HStack(spacing: 16) {
                    Text(job.project.name)
                    Text(job.status.rawValue.capitalized)
                    if let started = job.startedAt {
                        Text("Started \(started.formatted(Calendar.current.isDateInToday(started) ? .dateTime.hour().minute().second() : .dateTime.month().day().hour().minute()))")
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(job.duration.map(Fmt.duration) ?? "")
                    }
                    if let failure = job.failure { Text(failure).foregroundStyle(.red) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let result = job.prettyResult {
                    DisclosureGroup("Result") {
                        ScrollView {
                            Text(result).font(.caption.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 180)
                    }
                    .font(.callout)
                }
            }
            .padding(16)
            Divider()
            LogView(job: job)
        }
        .task(id: job.id) { job.loadLogIfNeeded() }
    }
}

struct LogView: View {
    let job: Job
    @State private var follow = true

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(job.lines) { line in
                        Text(line.text.isEmpty ? " " : line.text)
                            .foregroundStyle(color(for: line.text))
                            .fixedSize(horizontal: true, vertical: false)
                            .id(line.id)
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .onChange(of: job.lines.count) { _, count in
                if follow, count > 0 { proxy.scrollTo(count - 1, anchor: .bottomLeading) }
            }
            .onAppear { if let last = job.lines.last { proxy.scrollTo(last.id, anchor: .bottomLeading) } }
            .overlay(alignment: .bottomTrailing) {
                Toggle("Follow", isOn: $follow).toggleStyle(.button).controlSize(.small).padding(8)
            }
        }
    }

    private func color(for text: String) -> Color {
        if text.hasPrefix("✗") || text.localizedCaseInsensitiveContains("error") { return .red }
        if text.hasPrefix("✓") { return .green }
        if text.hasPrefix("!") || text.hasPrefix("── ") { return .orange }
        if text.hasPrefix("RESULT_JSON:") || text.hasPrefix("$ ") || text.hasPrefix("+ ") { return .blue }
        return .primary
    }
}
