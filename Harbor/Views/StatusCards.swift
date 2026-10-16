import AppKit
import SwiftUI

/// Status tab: this project's running and recent jobs, newest first.
struct ProjectJobsCard: View {
    @Environment(AppModel.self) private var model
    let project: Project

    private var jobs: [Job] { model.jobs.jobs.filter { $0.project.id == project.id }.reversed() }

    var body: some View {
        let jobs = jobs
        let active = jobs.filter(\.status.isActive)
        Card("Jobs", systemImage: "list.bullet.rectangle") {
            Button("All Jobs") { model.selection = .jobs }.buttonStyle(.link)
        } content: {
            if jobs.isEmpty {
                Text("Nothing has run for this app yet.").font(.callout).foregroundStyle(.secondary)
            }
            // Every active job, then recent finished ones up to 5 rows.
            ForEach(active + jobs.filter { !$0.status.isActive }.prefix(max(0, 5 - active.count))) { job in
                Button { model.showJob(job) } label: { row(job) }
                    .buttonStyle(.plain)
                    .help("Open in Jobs")
            }
        }
    }

    private func row(_ job: Job) -> some View {
        HStack(spacing: 10) {
            JobStatusIcon(status: job.status).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(job.title).lineLimit(1)
                Text(job.kind.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(Self.when(job)).monospacedDigit()
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(job.duration.map(Fmt.duration) ?? "waiting").monospacedDigit()
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .contentShape(.rect)
    }

    /// "Started 14:02" today, "Started Oct 15, 14:02" before; "Queued …" if it hasn't started.
    static func when(_ job: Job) -> String {
        let date = job.startedAt ?? job.queuedAt
        let style: Date.FormatStyle = Calendar.current.isDateInToday(date)
            ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day().hour().minute()
        return "\(job.startedAt == nil ? "Queued" : "Started") \(date.formatted(style))"
    }
}

/// Status tab: the .ipa / .aab / .apk files `eas build --local` left in <repo>/build.
struct LocalBuildsCard: View {
    @Environment(AppModel.self) private var model
    let project: Project
    @State private var artifacts: [LocalArtifact] = []

    /// Changes whenever a build or submit job for this project starts or ends, to rescan.
    private var buildJobsKey: [String] {
        model.jobs.jobs.filter { $0.project.id == project.id && $0.kind == .build }.map { "\($0.id)\($0.status)" }
    }

    private var runningBuild: Job? {
        model.jobs.jobs.first { $0.project.id == project.id && $0.kind == .build && $0.status.isActive }
    }

    var body: some View {
        Card("Local builds", systemImage: "desktopcomputer") {
            Button("Show Folder", systemImage: "folder") {
                NSWorkspace.shared.open(LocalArtifact.folder(project))
            }
            .buttonStyle(.link)
            .disabled(!FileManager.default.fileExists(atPath: LocalArtifact.folder(project).path))
        } content: {
            if let job = runningBuild {
                Button { model.showJob(job) } label: {
                    HStack(spacing: 10) {
                        JobStatusIcon(status: job.status).frame(width: 16)
                        Text(job.title).lineLimit(1)
                        Spacer()
                        Text(ProjectJobsCard.when(job)).font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .font(.callout)
            }
            if artifacts.isEmpty && runningBuild == nil {
                Text("No local builds in build/. Releases built on this Mac land here.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(artifacts.prefix(6)) { a in
                HStack(spacing: 10) {
                    Image(systemName: a.platform == "ios" ? "apple.logo" : "smartphone")
                        .frame(width: 16).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(a.version ?? a.url.lastPathComponent).monospacedDigit()
                        Text("\(a.url.pathExtension) · \(a.size.formatted(.byteCount(style: .file)))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(Fmt.relative(a.modified)).font(.caption).foregroundStyle(.secondary)
                    Button("Show in Finder", systemImage: "magnifyingglass") {
                        NSWorkspace.shared.activateFileViewerSelecting([a.url])
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help(a.url.path)
                }
                .font(.callout)
            }
        }
        .task(id: buildJobsKey) { artifacts = LocalArtifact.scan(project) }
    }
}

struct LocalArtifact: Identifiable {
    var url: URL
    var platform: String
    var version: String?
    var size: Int
    var modified: Date
    var id: URL { url }

    static func folder(_ project: Project) -> URL { project.repoURL.appending(path: "build", directoryHint: .isDirectory) }

    /// release.sh names them <platform>-<version>.<ext>, e.g. android-2.1.2.aab.
    static func scan(_ project: Project) -> [LocalArtifact] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder(project), includingPropertiesForKeys: keys)) ?? []
        return urls.compactMap { url -> LocalArtifact? in
            let ext = url.pathExtension.lowercased()
            guard ["ipa", "aab", "apk"].contains(ext), let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            let stem = url.deletingPathExtension().lastPathComponent
            let parts = stem.split(separator: "-", maxSplits: 1).map(String.init)
            return LocalArtifact(url: url, platform: ext == "ipa" ? "ios" : "android",
                                 version: parts.count == 2 ? parts[1] : nil,
                                 size: values.fileSize ?? 0, modified: values.contentModificationDate ?? .distantPast)
        }
        .sorted { $0.modified > $1.modified }
    }
}
