import AppKit
import SwiftData
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Query(sort: [SortDescriptor(\Project.sortIndex), SortDescriptor(\Project.createdAt)]) private var projects: [Project]
    @State private var addingProject = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar(projects: projects, addProject: { addingProject = true })
                .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            switch model.selection {
            case .project(let id):
                if let project = projects.first(where: { $0.id == id }) {
                    ProjectDetailView(project: project).id(project.id)
                } else {
                    ContentUnavailableView("App not found", systemImage: "questionmark.folder",
                                           description: Text("It may have been removed. Pick another app in the sidebar."))
                }
            case .jobs:
                JobsView()
            case .overview, nil:
                OverviewView(projects: projects, addProject: { addingProject = true })
            }
        }
        .overlay { ToastHost(center: model.toasts) }
        .sheet(isPresented: $addingProject) { AddProjectSheet() }
        .task { await model.autoRefreshLoop() }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    @Environment(AppModel.self) private var model
    let projects: [Project]
    let addProject: () -> Void

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            Section("Workspace") {
                Label { Text("Overview").font(.geist(.body, .medium)) } icon: { Image(systemName: "square.grid.2x2") }
                    .tag(SidebarItem.overview)
                    .help("Every app at a glance: what's local, what's live in the stores, the last OTA")
                Label { Text("Jobs").font(.geist(.body, .medium)) } icon: { Image(systemName: "terminal") }
                    .badge(model.jobs.activeCount)
                    .tag(SidebarItem.jobs)
                    .help("Running and past builds, uploads and OTAs, with live logs")
            }
            Section {
                ForEach(projects) { project in
                    SidebarProjectRow(project: project)
                        .tag(SidebarItem.project(project.id))
                }
                if projects.isEmpty {
                    Text("No apps yet").font(.geist(.callout)).foregroundStyle(.tertiary)
                }
            } header: {
                Text("Apps")
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button(action: addProject) {
                Label("Add App", systemImage: "plus")
                    .font(.geist(.callout, .semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(12)
            .help("Add an Expo app repo. Harbor checks it and sets up the release scripts.")
        }
        .toolbar {
            ToolbarItem {
                Button("Add App", systemImage: "plus", action: addProject)
                    .help("Add an Expo app repo (checks it, then sets it up)")
            }
        }
    }
}

private struct SidebarProjectRow: View {
    @Environment(AppModel.self) private var model
    let project: Project

    var body: some View {
        let running = model.jobs.hasActiveJob(for: project.id)
        let error = model.status.errors[project.id]
        HStack(spacing: 10) {
            ProjectIconView(project: project, size: 24)
            VStack(alignment: .leading, spacing: 0) {
                Text(project.name).font(.geist(.body, .medium)).lineLimit(1)
                if let version = model.status.reports[project.id]?.local.version {
                    Text("v\(version)").font(.code(.caption2)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if running {
                ProgressView().controlSize(.mini).help("A job is running for this app")
            } else if error != nil {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(Tone.danger.color)
                    .font(.system(size: 11))
                    .help(error ?? "")
            }
        }
        .padding(.vertical, 1)
        .help(project.displayPath)
    }
}

// MARK: - Overview

struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("harbor.showGuide") private var showGuide = true
    /// Each app card's height, so the Add card can match them.
    @State private var cardHeights: [UUID: CGFloat] = [:]
    let projects: [Project]
    let addProject: () -> Void

    var body: some View {
        Group {
            if projects.isEmpty {
                WelcomeView(addProject: addProject)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        PageHeader("Your apps",
                                   subtitle: "\(projects.count) app\(projects.count == 1 ? "" : "s") · local builds, store releases and OTA updates, all from this Mac") {
                            jobsButton
                        }
                        statsStrip
                        if showGuide {
                            HowItWorks(dismiss: { withAnimation(.smooth) { showGuide = false } })
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 18)], spacing: 18) {
                            ForEach(projects) { project in
                                ProjectCard(project: project) { model.selection = .project(project.id) }
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeights[project.id] = $0 }
                            }
                            AddAppCard(height: projects.compactMap { cardHeights[$0.id] }.max() ?? 230, action: addProject)
                        }
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 28)
                    .frame(maxWidth: 1400)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle("Overview")
        .toolbar {
            ToolbarItemGroup {
                if !showGuide && !projects.isEmpty {
                    Button("How Harbor Works", systemImage: "questionmark.circle") { withAnimation(.smooth) { showGuide = true } }
                        .help("Show the four steps from adding an app to shipping an update")
                }
                Button("Refresh All", systemImage: "arrow.clockwise") { Task { await model.refreshAll() } }
                    .disabled(projects.isEmpty)
                    .help("Refresh every app's status and store data (⇧⌘R)")
            }
        }
    }

    @ViewBuilder
    private var jobsButton: some View {
        let running = model.jobs.jobs.filter(\.status.isRunning).count
        let queued = model.jobs.jobs.filter { $0.status == .queued }.count
        if running + queued > 0 {
            Button { model.selection = .jobs } label: {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("\(running) running\(queued > 0 ? " · \(queued) queued" : "")").font(.geist(.callout, .semibold))
                }
                .padding(.horizontal, 6)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .help("Open Jobs to watch the live logs")
        }
    }

    private var statsStrip: some View {
        let running = model.jobs.jobs.filter(\.status.isActive).count
        let problems = projects.filter { model.status.errors[$0.id] != nil }.count
        let failedToday = model.jobs.jobs.filter { $0.status == .failed && ($0.startedAt ?? $0.queuedAt) > .now.addingTimeInterval(-86_400) }.count
        let lastOTA = projects.compactMap { p in model.status.reports[p.id]?.lastOTA.map { (p, $0) } }
            .max { ($0.1.createdAt ?? "") < ($1.1.createdAt ?? "") }
        let latestFailure = model.jobs.jobs.last { $0.status == .failed && ($0.startedAt ?? $0.queuedAt) > .now.addingTimeInterval(-86_400) }
        let erroredProject = projects.first { model.status.errors[$0.id] != nil }
        return HStack(spacing: 14) {
            StatTile(title: "Apps", value: "\(projects.count)", detail: platformsSummary, systemImage: "app.badge", tone: .accent)
            StatTile(title: "Jobs", value: "\(running)", detail: running == 0 ? "Nothing running" : "running or queued",
                     systemImage: "terminal", tone: running > 0 ? .info : .neutral,
                     actionHelp: "Open Jobs to see live logs and history") { model.selection = .jobs }
            StatTile(title: "Needs attention", value: "\(problems + failedToday)",
                     detail: problems + failedToday == 0 ? "All clear" : [problems > 0 ? "\(problems) status error\(problems == 1 ? "" : "s")" : nil,
                                                                          failedToday > 0 ? "\(failedToday) failed job\(failedToday == 1 ? "" : "s") today" : nil]
                        .compactMap(\.self).joined(separator: " · "),
                     systemImage: problems + failedToday == 0 ? "checkmark.shield" : "exclamationmark.triangle",
                     tone: problems + failedToday == 0 ? .success : .danger,
                     actionHelp: latestFailure.map { "Open the latest failed job: \($0.title)" }
                        ?? erroredProject.map { "Open \($0.name) to see its status error" }
                        ?? "Nothing needs attention. Open Jobs to see the history") {
                if let latestFailure {
                    model.showJob(latestFailure)
                } else if let erroredProject {
                    model.projectTabs[erroredProject.id] = .status
                    model.selection = .project(erroredProject.id)
                } else {
                    model.selection = .jobs
                }
            }
            StatTile(title: "Latest OTA", value: lastOTA?.1.ageText ?? "—",
                     detail: lastOTA.map { "\($0.0.name) · \($0.1.branch)" } ?? "No updates published yet",
                     systemImage: "bolt.fill", tone: .warning,
                     actionHelp: lastOTA.map { "Open \($0.0.name)'s OTA updates" }) {
                if let project = lastOTA?.0 {
                    model.projectTabs[project.id] = .status
                    model.selection = .project(project.id)
                }
            }
        }
    }

    private var platformsSummary: String {
        let ios = projects.filter(\.supportsIOS).count, android = projects.filter(\.supportsAndroid).count
        return "\(ios) iOS · \(android) Android"
    }
}

/// A single number on the Overview's summary strip.
struct StatTile: View {
    let title: String
    let value: String
    let detail: String
    let systemImage: String
    var tone: Tone = .accent
    /// What a click does, as a tooltip. A tile with no help isn't clickable.
    var actionHelp: String?
    var action: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        if let action, let actionHelp {
            Button(action: action) { tile(clickable: true) }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .help(actionHelp)
                .accessibilityHint(actionHelp)
                .animation(.smooth(duration: 0.18), value: hovering)
        } else {
            tile(clickable: false).help(detail)
        }
    }

    private func tile(clickable: Bool) -> some View {
        HStack(spacing: 12) {
            IconBadge(systemImage: systemImage, tone: tone, size: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.geist(.caption, .medium)).foregroundStyle(.secondary)
                Text(value).font(.geist(.title2, .semibold)).monospacedDigit().lineLimit(1)
                Text(detail).font(.geist(.caption2, .regular))
                    .foregroundStyle(tone == .danger ? AnyShapeStyle(tone.color) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if clickable {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hovering ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .offset(x: hovering ? 2 : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .surface(radius: Radius.large, padding: 14, highlighted: hovering)
        .contentShape(.rect(cornerRadius: Radius.large))
    }
}

/// The four steps from a repo to an update in users' hands.
struct HowItWorks: View {
    var dismiss: (() -> Void)?

    static let steps: [(String, String, String)] = [
        ("plus.app", "Add an app", "Pick an Expo repo. Harbor checks it and writes its release scripts."),
        ("key.horizontal", "Connect the stores", "Import your App Store Connect key and Play service account in Settings."),
        ("shippingbox", "Release a build", "Preview (dry run) first. Run unlocks only when the preview passes."),
        ("bolt", "Ship OTA updates", "Publish JS fixes over the air. Native changes are blocked automatically."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("How Harbor works", systemImage: "map").font(.geist(.headline))
                Spacer()
                if let dismiss {
                    IconButton("Hide", systemImage: "xmark", help: "Hide this guide (bring it back with the ? button in the toolbar)", action: dismiss)
                }
            }
            HStack(alignment: .top, spacing: 12) {
                ForEach(Array(Self.steps.enumerated()), id: \.offset) { index, step in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            IconBadge(systemImage: step.0, tone: .accent, size: 30)
                            Text("\(index + 1)").font(.code(.caption, .semibold)).foregroundStyle(.tertiary)
                        }
                        Text(step.1).font(.geist(.callout, .semibold))
                        Text(step.2).font(.geist(.caption)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    if index < Self.steps.count - 1 {
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary).padding(.top, 9)
                    }
                }
            }
        }
        .surface(radius: Radius.large, padding: 18)
        .background(
            LinearGradient(colors: [Color.accentColor.opacity(0.10), .clear], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: .rect(cornerRadius: Radius.large, style: .continuous))
    }
}

/// The first thing a new user sees: what Harbor is, and one button to start.
private struct WelcomeView: View {
    let addProject: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable().frame(width: 104, height: 104)
                        .shadow(color: .accentColor.opacity(0.35), radius: 24, y: 10)
                    Text("Ship your Expo apps from one window").font(.geist(.largeTitle)).multilineTextAlignment(.center)
                    Text("Builds, store uploads, App Store and Google Play promotion, and OTA updates. Everything runs on your Mac, and every risky step gets a dry run first.")
                        .font(.geist(.body)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 520)
                    Button(action: addProject) {
                        Label("Add Your First App", systemImage: "plus")
                            .font(.geist(.body, .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 3)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.extraLarge)
                    .keyboardShortcut("n", modifiers: .command)
                    .help("Choose an Expo app repo to add (⌘N)")
                    .padding(.top, 6)
                }
                HowItWorks()
                    .frame(maxWidth: 860)
            }
            .padding(40)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
    }
}

private struct AddAppCard: View {
    /// The app cards' height, so the grid lines up.
    let height: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(.tint.opacity(hovering ? 0.2 : 0.12), in: .circle)
                    .foregroundStyle(.tint)
                Text("Add another app").font(.geist(.callout, .semibold))
                Text("Choose an Expo repo").font(.geist(.caption)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(
                RoundedRectangle(cornerRadius: Radius.xl, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [6, 5]))
                    .foregroundStyle(hovering ? AnyShapeStyle(.tint.opacity(0.6)) : AnyShapeStyle(.separator))
            )
            .contentShape(.rect(cornerRadius: Radius.xl))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
        .help("Add an Expo app repo")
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
        let error = model.status.errors[project.id]

        Button(action: open) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    ProjectIconView(project: project, size: 52)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(project.name).font(.geist(.title3, .semibold)).lineLimit(1)
                        Text(project.iosBundleID.isEmpty ? project.displayPath : project.iosBundleID)
                            .font(.code(.caption)).foregroundStyle(.secondary).lineLimit(1)
                        PlatformBadges(ios: project.supportsIOS, android: project.supportsAndroid)
                    }
                    Spacer()
                    statusPill(error: error)
                }

                HStack(spacing: 8) {
                    VersionTile(title: "Local", value: local?.0 ?? "—",
                                detail: local.map { "iOS \($0.1 ?? "?") · Android \($0.2 ?? "?")" } ?? "",
                                health: .idle, systemImage: "laptopcomputer", compact: true)
                    if project.supportsIOS {
                        let t = store.iosTile
                        VersionTile(title: "App Store", value: t.value, detail: t.detail,
                                    health: t.health, systemImage: "apple.logo", compact: true)
                    }
                    if project.supportsAndroid {
                        let t = store.playTile
                        VersionTile(title: "Google Play", value: t.value, detail: t.detail,
                                    health: t.health, systemImage: "smartphone", compact: true)
                    }
                }

                HStack(spacing: 8) {
                    Image(systemName: "bolt.fill").foregroundStyle(Tone.warning.color).font(.system(size: 10, weight: .bold))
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
                .font(.geist(.caption))
                .padding(.horizontal, 11).padding(.vertical, 8)
                .background(Tone.warning.color.opacity(0.07), in: .rect(cornerRadius: Radius.small, style: .continuous))

                HStack(spacing: 6) {
                    if let error {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(Tone.danger.color)
                        Text(error).foregroundStyle(Tone.danger.color).lineLimit(1)
                    } else {
                        Image(systemName: "clock").foregroundStyle(.tertiary)
                        Text("Updated \(Fmt.relative(project.statusFetchedAt))").foregroundStyle(.tertiary)
                    }
                    Spacer()
                    HStack(spacing: 3) {
                        Text("Open")
                        Image(systemName: "arrow.right")
                    }
                    .font(.geist(.caption, .semibold))
                    .foregroundStyle(.tint)
                    .opacity(hovering ? 1 : 0)
                    .offset(x: hovering ? 0 : -4)
                }
                .font(.geist(.caption2, .regular))
            }
            .surface(radius: Radius.xl, padding: 18, highlighted: hovering)
            .scaleEffect(hovering ? 1.006 : 1)
            .contentShape(.rect(cornerRadius: Radius.xl))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
        .help("Open \(project.name): status, releases, OTA updates and settings")
    }

    @ViewBuilder
    private func statusPill(error: String?) -> some View {
        if model.jobs.hasActiveJob(for: project.id) {
            Chip(text: "Running", systemImage: "gearshape.2.fill", tone: .info).help("A job is running for this app")
        } else if model.isRefreshing(project.id) {
            ProgressView().controlSize(.small).help("Refreshing status and store data")
        } else if error != nil {
            Chip(text: "Problem", systemImage: "exclamationmark", tone: .danger).help(error ?? "")
        }
    }
}
