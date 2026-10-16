import SwiftData
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Query(sort: [SortDescriptor(\Project.sortIndex), SortDescriptor(\Project.createdAt)]) private var projects: [Project]
    @State private var addingProject = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selection) {
                Label("Overview", systemImage: "square.grid.2x2").tag(SidebarItem.overview)
                Label("Jobs", systemImage: "list.bullet.rectangle.portrait")
                    .badge(model.jobs.activeCount)
                    .tag(SidebarItem.jobs)
                Section("Apps") {
                    ForEach(projects) { project in
                        HStack(spacing: 8) {
                            ProjectIconView(project: project, size: 20)
                            Text(project.name).lineLimit(1)
                            Spacer()
                            if model.jobs.hasActiveJob(for: project.id) {
                                ProgressView().controlSize(.mini)
                            }
                        }
                        .tag(SidebarItem.project(project.id))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
            .toolbar {
                ToolbarItem {
                    Button("Add App", systemImage: "plus") { addingProject = true }
                        .help("Add an app repo")
                }
            }
        } detail: {
            switch model.selection {
            case .project(let id):
                if let project = projects.first(where: { $0.id == id }) {
                    ProjectDetailView(project: project).id(project.id)
                } else {
                    ContentUnavailableView("App not found", systemImage: "questionmark.folder")
                }
            case .jobs:
                JobsView()
            case .overview, nil:
                OverviewView(projects: projects, addProject: { addingProject = true })
            }
        }
        .sheet(isPresented: $addingProject) { AddProjectSheet() }
        .task { await model.autoRefreshLoop() }
    }
}

struct OverviewView: View {
    @Environment(AppModel.self) private var model
    let projects: [Project]
    let addProject: () -> Void

    var body: some View {
        Group {
            if projects.isEmpty {
                ContentUnavailableView {
                    Label("No apps yet", systemImage: "shippingbox")
                } description: {
                    Text("Add an Expo app repo. If it uses EAS Update, Harbor adds its release scripts.")
                } actions: {
                    Button("Add App…", action: addProject).buttonStyle(.borderedProminent)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        header
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), spacing: 18)], spacing: 18) {
                            ForEach(projects) { project in
                                ProjectCard(project: project) { model.selection = .project(project.id) }
                            }
                        }
                    }
                    .padding(28)
                }
            }
        }
        .navigationTitle("Overview")
        .toolbar {
            ToolbarItem {
                Button("Refresh All", systemImage: "arrow.clockwise") { Task { await model.refreshAll() } }
                    .disabled(projects.isEmpty)
                    .help("Refresh status and store data (⇧⌘R)")
            }
        }
    }

    private var header: some View {
        let running = model.jobs.jobs.filter(\.status.isRunning).count
        let queued = model.jobs.jobs.filter { $0.status == .queued }.count
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Your apps").font(.largeTitle.weight(.bold))
                Text("\(projects.count) app\(projects.count == 1 ? "" : "s") · local builds, store releases and OTA updates")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if running + queued > 0 {
                Button { model.selection = .jobs } label: {
                    Label("\(running) running\(queued > 0 ? ", \(queued) queued" : "")", systemImage: "gearshape.2.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }
}

struct ProjectCard: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        let report = model.status.reports[project.id]
        let store = model.store.snapshots[project.id] ?? StoreSnapshot()
        let local = report?.local.version.map { ($0, report?.local.iosBuildNumber, report?.local.androidVersionCode.map(String.init)) }
            ?? LocalVersionFile.read(repoPath: project.repoPath).map { ($0.version, Optional($0.iosBuildNumber), Optional(String($0.androidVersionCode))) }

        Button(action: open) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    ProjectIconView(project: project, size: 54)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(project.name).font(.title3.weight(.semibold))
                        Text(project.iosBundleID.isEmpty ? project.displayPath : project.iosBundleID)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        PlatformBadges(ios: project.supportsIOS, android: project.supportsAndroid)
                    }
                    Spacer()
                    if model.jobs.hasActiveJob(for: project.id) {
                        Label("Running", systemImage: "gearshape.2.fill")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.tint.opacity(0.15), in: .capsule)
                            .foregroundStyle(.tint)
                    } else if model.isRefreshing(project.id) {
                        ProgressView().controlSize(.small)
                    }
                }

                HStack(spacing: 8) {
                    VersionTile(title: "Local", value: local?.0 ?? "—",
                                detail: local.map { "iOS \($0.1 ?? "?") · Android \($0.2 ?? "?")" } ?? "",
                                health: .idle, compact: true)
                    if project.supportsIOS {
                        let t = store.iosTile
                        VersionTile(title: "App Store", value: t.value, detail: t.detail,
                                    health: t.health, compact: true)
                    }
                    if project.supportsAndroid {
                        let t = store.playTile
                        VersionTile(title: "Google Play", value: t.value, detail: t.detail,
                                    health: t.health, compact: true)
                    }
                }

                HStack(spacing: 8) {
                    Image(systemName: "bolt.fill").foregroundStyle(.yellow).font(.caption)
                    if let ota = report?.lastOTA {
                        Text(ota.title).lineLimit(1)
                        Spacer(minLength: 8)
                        Text("\(ota.branch) · \(ota.runtimeVersion) · \(ota.ageText)")
                            .foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("No OTA updates yet").foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                .font(.caption)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(.quaternary.opacity(0.3), in: .rect(cornerRadius: 8, style: .continuous))

                HStack {
                    if let error = model.status.errors[project.id] {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).lineLimit(1)
                    }
                    Spacer()
                    Text("Updated \(Fmt.relative(project.statusFetchedAt))").foregroundStyle(.tertiary)
                }
                .font(.caption2)
            }
            .padding(18)
            .background(.background.secondary, in: .rect(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(hovering ? AnyShapeStyle(.tint.opacity(0.5)) : AnyShapeStyle(.separator.opacity(0.6)), lineWidth: hovering ? 1 : 0.5))
            .shadow(color: .black.opacity(hovering ? 0.18 : 0.08), radius: hovering ? 16 : 6, y: hovering ? 8 : 3)
            .scaleEffect(hovering ? 1.008 : 1)
            .contentShape(.rect(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
    }
}
