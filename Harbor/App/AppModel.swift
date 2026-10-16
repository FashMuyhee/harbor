import Foundation
import Observation
import SwiftData

@MainActor @Observable
final class AppModel {
    let container: ModelContainer
    let jobs = JobQueue()
    let status: StatusService
    let store: StoreService

    var selection: SidebarItem? = .overview
    var selectedJobID: UUID?

    /// Status and store data older than this are refreshed in the background.
    static let refreshInterval: TimeInterval = 5 * 60

    init(container: ModelContainer) {
        self.container = container
        status = StatusService(context: container.mainContext)
        store = StoreService(context: container.mainContext)
        for project in allProjects() {
            status.warm(project)
            store.warm(project)
        }
        backfillIcons()
        jobs.onFinish = { [weak self] job in
            guard let self else { return }
            switch job.kind {
            case .preview: break
            case .store: Task { await self.store.refresh(job.project) }
            case .build, .ota: Task { await self.status.refresh(job.project) }
            }
        }
    }

    var context: ModelContext { container.mainContext }

    /// Projects added before icons were detected get theirs from `expo config`.
    private func backfillIcons() {
        for project in allProjects() where project.iconPath.isEmpty {
            let id = project.id, path = project.repoPath
            Task {
                let detected = await ProjectDetector.detect(repoPath: path)
                if !detected.iconPath.isEmpty, let project = self.project(id) {
                    project.iconPath = detected.iconPath
                    try? self.context.save()
                }
            }
        }
    }

    func allProjects() -> [Project] {
        (try? container.mainContext.fetch(FetchDescriptor<Project>(sortBy: [SortDescriptor(\.sortIndex), SortDescriptor(\.createdAt)])))
            ?? []
    }

    func project(_ id: UUID) -> Project? { context.project(id) }

    func isRefreshing(_ id: UUID) -> Bool { status.loading.contains(id) || store.loading.contains(id) }

    func refresh(_ project: Project) async {
        let ref = project.ref
        await withDiscardingTaskGroup { group in
            group.addTask { await self.status.refresh(ref) }
            group.addTask { await self.store.refresh(ref) }
        }
    }

    func refreshAll() async {
        for project in allProjects() { await refresh(project) }
    }

    /// Keeps cached data fresh while the window is open. Skips projects with a
    /// build/OTA in flight: status.sh would race the script's git changes.
    func autoRefreshLoop() async {
        while !Task.isCancelled {
            for project in allProjects() where !jobs.hasActiveJob(for: project.id) {
                let ref = project.ref
                if status.isStale(project, after: Self.refreshInterval) { await status.refresh(ref) }
                if store.isStale(project, after: Self.refreshInterval) { await store.refresh(ref) }
            }
            try? await Task.sleep(for: .seconds(60))
        }
    }

    func showJob(_ job: Job) {
        selectedJobID = job.id
        selection = .jobs
    }

    func addProject(_ project: Project) {
        project.sortIndex = (allProjects().map(\.sortIndex).max() ?? -1) + 1
        context.insert(project)
        try? context.save()
        selection = .project(project.id)
        Task { await refresh(project) }
    }

    func removeProject(_ project: Project) {
        Secret.deleteAll(project.id)
        if selection == .project(project.id) { selection = .overview }
        context.delete(project)
        try? context.save()
    }
}
