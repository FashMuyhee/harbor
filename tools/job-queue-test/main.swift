// Exercises JobQueue's scheduling rules and history with real processes
// (a fake script that sleeps), outside the app:
//
//   tools/job-queue-test/run.sh
//
// Compiled together with Harbor's sources minus HarborApp.swift.
import Foundation

@MainActor
func runTests() async -> Bool {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "harbor-queue-test-\(UUID().uuidString)")
    let repo = root.appending(path: "repo")
    try! fm.createDirectory(at: repo.appending(path: "scripts"), withIntermediateDirectories: true)
    // Prints its label, sleeps, exits with the given code.
    let script = repo.appending(path: "scripts/fake.sh")
    try! "#!/bin/bash\necho \"start $1\"\nsleep \"$2\"\necho \"end $1\"\nexit \"${3:-0}\"\n".write(to: script, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    UserDefaults.standard.set("true", forKey: Shell.preludeKey)
    Job.logDirectory = root.appending(path: "Logs")

    func ref(_ name: String) -> ProjectRef {
        let p = Project(name: name, repoPath: repo.path)
        return p.ref
    }
    let a = ref("A"), b = ref("B")
    let history = root.appending(path: "jobs.json")
    let queue = JobQueue(historyURL: history)
    var ok = true
    func check(_ condition: Bool, _ what: String) {
        print(condition ? "✓ \(what)" : "✗ \(what)")
        if !condition { ok = false }
    }
    func job(_ p: ProjectRef, _ kind: Job.Kind, _ label: String, _ secs: Double, exit: Int = 0) -> Job {
        queue.enqueue(Job(project: p, kind: kind, title: label, script: "scripts/fake.sh", args: [label, String(secs), String(exit)]))
    }
    func waitIdle() async {
        while queue.activeCount > 0 { try? await Task.sleep(for: .milliseconds(100)) }
    }

    // 1. A build runs alone; an OTA queued behind it waits, and so does a
    //    later OTA for another project (FIFO: no overtaking a waiting job).
    let build1 = job(a, .build, "build1", 1.5)
    let otaA = job(a, .ota, "otaA", 0.5)
    let otaB = job(b, .ota, "otaB", 0.5)
    let preview = job(a, .preview, "preview", 0.3)
    check(build1.status == .running, "build starts immediately")
    check(otaA.status == .queued && otaB.status == .queued, "OTAs wait for the build")
    check(preview.status == .running, "a preview starts alongside a build")
    await waitIdle()
    check(otaA.startedAt! >= build1.endedAt!, "OTA A started after the build ended")
    check(otaB.startedAt! >= build1.endedAt!, "OTA B started after the build ended")
    check(abs(otaA.startedAt!.timeIntervalSince(otaB.startedAt!)) < 0.5, "OTAs for different projects run together")

    // 2. Two OTAs for the same project run one after the other; a build waits
    //    for running OTAs, and an OTA queued after that build waits for it.
    let ota1 = job(a, .ota, "ota1", 0.8)
    let ota2 = job(a, .ota, "ota2", 0.3)
    let build2 = job(b, .build, "build2", 0.5)
    let ota3 = job(b, .ota, "ota3", 0.2)
    check(ota1.status == .running && ota2.status == .queued, "second OTA for the same project waits")
    check(build2.status == .queued && ota3.status == .queued, "build waits for OTAs; later OTA waits for the build")
    await waitIdle()
    check(ota2.startedAt! >= ota1.endedAt!, "same-project OTAs are serial")
    check(build2.startedAt! >= ota2.endedAt!, "build ran after every OTA before it")
    check(ota3.startedAt! >= build2.endedAt!, "OTA after the build waited for it")

    // 3. Cancel: a queued job is dropped, a running one is killed.
    let long = job(a, .build, "long", 30)
    let behind = job(a, .ota, "behind", 0.1)
    try? await Task.sleep(for: .milliseconds(300))
    queue.cancel(behind)
    check(behind.status == .cancelled && behind.startedAt == nil, "queued job cancels without starting")
    queue.cancel(long)
    await waitIdle()
    check(long.status == .cancelled && long.duration! < 5, "running build cancels promptly")

    // 4. Failure is reported.
    let failing = job(a, .ota, "failing", 0.1, exit: 3)
    await waitIdle()
    check(failing.status == .failed, "non-zero exit marks the job failed")

    // 4b. Retry queues a fresh copy of a failed job; a success can't be retried.
    check(failing.canRetry, "a failed job can be retried")
    let retried = queue.retry(failing)
    check(retried != nil && retried!.id != failing.id && retried!.args == failing.args, "retry copies the command")
    await waitIdle()
    check(retried?.lines.contains { $0.text == "── Retry ──" } == true, "the retry's log says so")
    check(!build1.canRetry && queue.retry(build1) == nil, "a succeeded job isn't retried")
    var storeRuns = 0
    let store = queue.runInApp(project: a, title: "store", summary: []) { _ in
        storeRuns += 1
        if storeRuns == 1 { throw HarborError("first try fails") }
    }
    await waitIdle()
    check(store.status == .failed && store.canRetry, "a failed in-app job can be retried")
    let storeRetry = queue.retry(store)
    await waitIdle()
    check(storeRetry?.status == .succeeded && storeRuns == 2, "retry runs the in-app work again")

    // 5. History: everything reloads, logs come back from disk, and a job
    //    that was running when Harbor quit is marked as such.
    let running = job(a, .build, "interrupted", 30)
    try? await Task.sleep(for: .milliseconds(300))
    let reloaded = JobQueue(historyURL: history)
    check(reloaded.jobs.count == queue.jobs.count, "history has every job (\(reloaded.jobs.count))")
    let restoredBuild = reloaded.job(id: build1.id)
    restoredBuild?.loadLogIfNeeded()
    check(restoredBuild?.status == .succeeded, "restored status")
    check(restoredBuild?.lines.contains { $0.text == "end build1" } == true, "restored log read from disk")
    let restoredRunning = reloaded.job(id: running.id)
    check(restoredRunning?.status == .failed && restoredRunning?.failure == "Harbor quit while it was running",
          "a job running at quit is marked interrupted")
    check(reloaded.job(id: failing.id)?.canRetry == true, "a restored script job can be retried")
    check(reloaded.job(id: store.id)?.canRetry == false, "a restored in-app job can't (its work is gone)")
    check(reloaded.job(id: retried!.id)?.retryOf == failing.id, "history remembers what a job retried")
    queue.cancelAll()
    await queue.waitForRunningJobs(timeout: .seconds(12))
    check(running.status == .cancelled, "cancelAll stops running jobs")

    // 6. Clearing finished jobs persists.
    queue.clearFinished()
    check(JobQueue(historyURL: history).jobs.isEmpty, "Clear Finished empties the history")

    let mode = (try? fm.attributesOfItem(atPath: history.path)[.posixPermissions] as? Int) ?? 0
    check(mode == 0o600, "history file is 0600")
    try? fm.removeItem(at: root)
    UserDefaults.standard.removeObject(forKey: Shell.preludeKey)
    return ok
}

let ok = await runTests()
exit(ok ? 0 : 1)
