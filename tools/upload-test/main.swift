// Exercises Transfer (stall watchdog, per-part retries, Google's resumable
// protocol) against tools/upload-test/server.py on localhost:
//
//   tools/upload-test/run.sh
//
// Compiled together with Harbor's sources minus HarborApp.swift.
import Foundation

@MainActor
func runTests(port: Int) async -> Bool {
    var ok = true
    func check(_ condition: Bool, _ what: String) {
        print(condition ? "✓ \(what)" : "✗ \(what)")
        if !condition { ok = false }
    }
    var lines: [String] = []
    let log: Transfer.Log = { line in lines.append(line); print("    | \(line)") }
    let base = "http://127.0.0.1:\(port)"
    // Fast limits so the test takes seconds: give up below 256 KB/s over 6 s.
    var fast = Transfer.Limits()
    fast.window = .seconds(6)
    fast.minBytesPerSecond = 256 << 10
    fast.logEvery = .seconds(5)
    fast.backoff = [.milliseconds(200)]
    fast.attempts = 3
    fast.idleTimeout = 20

    let file = FileManager.default.temporaryDirectory.appending(path: "harbor-upload-test-\(UUID().uuidString).bin")
    let size = 3 * (1 << 20) + 12345
    let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
    try! bytes.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    func fetch(_ path: String) async -> Data {
        (try? await URLSession.shared.data(from: URL(string: base + path)!).0) ?? Data()
    }

    // 1. App Store parts: one drops, one crawls (both resent on their own), one is fine.
    let third = Int64(size / 3)
    let ops = [("a", "drop-once"), ("b", "crawl-once"), ("c", "ok")].enumerated().map { i, p in
        let offset = Int64(i) * third
        let length = i == 2 ? Int64(size) - offset : third
        let json = #"{"method":"PUT","url":"\#(base)/part/\#(p.0)?mode=\#(p.1)","offset":\#(offset),"length":\#(length)}"#
        return try! JSONDecoder().decode(StoreUpload.Operation.self, from: Data(json.utf8))
    }
    lines = []
    let started = ContinuousClock.now
    do {
        try await StoreUpload.sendParts(of: file, ops, limits: fast, log: log)
        let sent = await fetch("/parts/a") + fetch("/parts/b") + fetch("/parts/c")
        check(sent == bytes, "App Store: every part arrived intact after a drop and a crawl")
        check(lines.contains { $0.contains("part 1/3") && $0.contains("Retrying") }, "App Store: the dropped part was retried on its own")
        check(lines.contains { $0.contains("part 2/3") && $0.contains("slowed to") }, "App Store: the crawling part was caught as a stall")
        check(lines.contains { $0.contains("/s") && $0.contains("of 3") }, "App Store: progress lines show speed")
        print("    (took \(ContinuousClock.now - started))")
    } catch {
        check(false, "App Store parts threw: \(error.localizedDescription)")
    }

    // 2. A part that always fails gives a clear error after the last try.
    lines = []
    let bad = try! JSONDecoder().decode(StoreUpload.Operation.self, from: Data(#"{"method":"PUT","url":"http://127.0.0.1:1/nothing","offset":0,"length":10}"#.utf8))
    do {
        try await StoreUpload.sendParts(of: file, [bad], limits: fast, log: log)
        check(false, "App Store: an unreachable part should fail")
    } catch {
        check(error.localizedDescription.contains("after 3 tries"), "App Store: gives up after 3 tries with a clear message (\(error.localizedDescription))")
    }

    // 3. Play: resumable session, the second chunk's connection drops; resumes from Google's Range.
    lines = []
    do {
        let data = try await Transfer.resumableUpload(start: URL(string: base + "/start")!, file: file, contentType: "application/octet-stream",
                                                      token: { "test-token" }, label: "Play", chunkSize: 1 << 20, limits: fast, log: log)
        let got = await fetch("/session-data")
        check(got == bytes, "Play: the bundle arrived intact (\(got.count) of \(bytes.count) bytes)")
        check(String(decoding: data, as: UTF8.self).contains("versionCode"), "Play: returned Google's final response")
        check(lines.contains { $0.contains("Retrying") }, "Play: the dropped chunk was retried")
        check(lines.contains { $0.contains("100%") }, "Play: progress reached 100%")
    } catch {
        check(false, "Play resumable threw: \(error.localizedDescription)")
    }
    return ok
}

let port = Int(CommandLine.arguments[1])!
let passed = await runTests(port: port)
print(passed ? "\nAll upload tests passed." : "\nSome upload tests FAILED.")
exit(passed ? 0 : 1)
