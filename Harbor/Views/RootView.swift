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
                Label("Jobs", systemImage: "list.bullet.rectangle")
                    .badge(model.jobs.activeCount)
                    .tag(SidebarItem.jobs)
                Section("Projects") {
                    ForEach(projects) { project in
                        HStack {
                            Label(project.name, systemImage: "app.badge")
                            Spacer()
                            if model.jobs.hasActiveJob(for: project.id) {
                                ProgressView().controlSize(.mini)
                            }
                        }
                        .tag(SidebarItem.project(project.id))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
            .toolbar {
                ToolbarItem {
                    Button("Add Project", systemImage: "plus") { addingProject = true }
                }
            }
        } detail: {
            switch model.selection {
            case .project(let id):
                if let project = projects.first(where: { $0.id == id }) {
                    ProjectDetailView(project: project).id(project.id)
                } else {
                    ContentUnavailableView("Project not found", systemImage: "questionmark.folder")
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
                    Label("No projects yet", systemImage: "shippingbox")
                } description: {
                    Text("Add an Expo app repo that has scripts/status.sh and scripts/release.sh.")
                } actions: {
                    Button("Add Project…", action: addProject).buttonStyle(.borderedProminent)
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 16)], spacing: 16) {
                        ForEach(projects) { project in
                            Button { model.selection = .project(project.id) } label: {
                                ProjectCard(project: project)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(20)
                }
            }
        }
        .navigationTitle("Overview")
        .toolbar {
            ToolbarItem {
                Button("Refresh All", systemImage: "arrow.clockwise") { Task { await model.refreshAll() } }
                    .disabled(projects.isEmpty)
            }
        }
    }
}

struct ProjectCard: View {
    @Environment(AppModel.self) private var model
    let project: Project

    var body: some View {
        let report = model.status.reports[project.id]
        let store = model.store.snapshots[project.id]
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(project.name).font(.title3.weight(.semibold))
                Spacer()
                if model.isRefreshing(project.id) { ProgressView().controlSize(.small) }
            }
            Text(project.displayPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Divider()
            row("Local") {
                Text(report?.local.summary ?? LocalVersionFile.read(repoPath: project.repoPath).map {
                    "\($0.version) (iOS \($0.iosBuildNumber), Android \($0.androidVersionCode))"
                } ?? "—")
            }
            if project.supportsIOS {
                row("App Store") { IOSStoreSummary(store: store) }
            }
            if project.supportsAndroid {
                row("Play") { PlayStoreSummary(store: store) }
            }
            row("Last OTA") {
                if let ota = report?.lastOTA {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(ota.title).lineLimit(1).truncationMode(.tail)
                        Text("\(ota.branch) · \(ota.runtimeVersion) · \(ota.ageText)").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
            }
            if let error = model.status.errors[project.id] {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            Text("Updated \(Fmt.relative(project.statusFetchedAt))").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: .rect(cornerRadius: 12))
        .contentShape(.rect)
    }

    private func row<V: View>(_ title: String, @ViewBuilder _ value: () -> V) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            value().multilineTextAlignment(.trailing)
        }
        .font(.callout)
    }
}

struct IOSStoreSummary: View {
    let store: StoreSnapshot?

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            if let ios = store?.ios {
                if let live = ios.live {
                    Text("\(live.versionString) · \(Fmt.state(live.state))")
                } else {
                    Text("Not live").foregroundStyle(.secondary)
                }
                if let pending = ios.pending {
                    Text("\(pending.versionString) · \(Fmt.state(pending.state))").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = store?.iosError {
                Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2)
            } else if store?.ios == nil {
                Text("—").foregroundStyle(.secondary)
            }
        }
    }
}

struct PlayStoreSummary: View {
    let store: StoreSnapshot?

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            if let tracks = store?.play {
                let live = tracks.filter { $0.live != nil }
                if live.isEmpty { Text("No releases").foregroundStyle(.secondary) }
                ForEach(live) { track in
                    Text("\(track.track): \(track.live?.summary ?? "")").font(track.track == "production" ? .callout : .caption)
                }
            }
            if let error = store?.playError {
                Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2)
            } else if store?.play == nil {
                Text("—").foregroundStyle(.secondary)
            }
        }
    }
}
