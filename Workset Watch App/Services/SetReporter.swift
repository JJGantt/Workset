import Foundation
import os
import SessionCore

/// Reports a counted set to the data layer, and amends it afterwards.
///
/// The watch stays dumb: it says how many reps happened and when, and nothing about
/// what movement it was. The exercise and weight are armed separately — "set the set
/// watcher to chest presses at 80 pounds" — and a trigger attaches that meaning. If
/// nothing is armed the report is stored and simply never becomes training data,
/// which is the right failure: losing a log entry is recoverable, guessing the
/// exercise is not.
///
/// Edits act on the REPORT, never on the training log directly, and only on a report
/// from the last two hours; the `workset` function holds that rule (see `DataLayer`).
enum SetReporter {

    /// Reports not yet stored. The gym is exactly where the watch has no connection, so a
    /// report is written here before it is sent and leaves only once the function has
    /// answered with its row, the way `CaptureUploader` keeps recordings. A resend of one
    /// the function did store (its answer was lost) is answered with the stored row.
    private static var queueDir: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true)
            .appendingPathComponent("pending-reports", isDirectory: true)
    }

    private struct Pending: Codable {
        let reps: Int
        let occurred_at: String
        let session: String
        let algorithm: String
        let queued: Date
        /// Sends that found no connection, so one that lands after them is reported as late.
        var misses = 0
    }

    private struct State {
        /// Reports with a request in flight, so a flush never sends one twice at once.
        var sending: Set<String> = []
        /// Who is waiting for each report's id, while this process lives.
        var waiting: [String: @Sendable (Int?) -> Void] = [:]
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// Report a finished set. Hands back the report id so the count can be corrected
    /// or the set removed from the wrist; later, if the report has to wait in the queue.
    static func report(reps: Int, at: Date, session: String, algorithm: String,
                       then: @escaping @Sendable (Int?) -> Void) {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let p = Pending(reps: reps, occurred_at: iso.string(from: at), session: session,
                        algorithm: algorithm, queued: Date())
        let name = UUID().uuidString
        state.withLock { $0.waiting[name] = then }
        do {
            guard let dir = queueDir else { throw CocoaError(.fileNoSuchFile) }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONEncoder().encode(p).write(to: dir.appendingPathComponent("\(name).json"), options: .atomic)
        } catch {
            // Not queued, so this one attempt is all that stands between the set and losing it.
            OpsLog.fail("set-queue-failed", ["reps": "\(reps)", "error": OpsLog.describe(error)], cause: error)
            state.withLock { _ = $0.sending.insert(name) }
            send(p, name: name, file: nil)
            return
        }
        flush()
    }

    /// Send every queued report. Called after each new one and whenever the app comes to the front.
    static func flush() {
        guard let dir = queueDir,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        for f in files where f.pathExtension == "json" {
            let name = f.deletingPathExtension().lastPathComponent
            guard state.withLock({ $0.sending.insert(name).inserted }) else { continue }
            guard let d = try? Data(contentsOf: f), let p = try? JSONDecoder().decode(Pending.self, from: d) else {
                // It can never be sent. Set aside rather than deleted, so whoever investigates has it.
                OpsLog.fail("set-queue-unreadable", ["file": name])
                do { try FileManager.default.moveItem(at: f, to: f.appendingPathExtension("bad")) }
                catch { OpsLog.fail("set-queue-unreadable", ["file": name, "error": OpsLog.describe(error)], cause: error) }
                state.withLock { _ = $0.sending.remove(name) }
                continue
            }
            send(p, name: name, file: f)
        }
    }

    private static func send(_ p: Pending, name: String, file: URL?) {
        let finish = { @Sendable (id: Int?) in
            let then = state.withLock { s -> (@Sendable (Int?) -> Void)? in
                s.sending.remove(name)
                return id == nil ? nil : s.waiting.removeValue(forKey: name)
            }
            then?(id)
        }
        let body: [String: Any] = ["reps": p.reps, "occurred_at": p.occurred_at,
                                   "session": p.session, "algorithm": p.algorithm]
        guard let req = DataLayer.request("report", "POST", json: body) else {
            OpsLog.fail("set-report-failed", ["reps": "\(p.reps)", "error": "no token"])
            return finish(nil)
        }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let why = OpsLog.failure(resp, err) {
                if let f = file, err != nil {
                    // No connection is what the queue is for: it stays, the next flush sends it, and
                    // landing late is reported then.
                    var missed = p
                    missed.misses += 1
                    do { try JSONEncoder().encode(missed).write(to: f, options: .atomic) }
                    catch { OpsLog.fail("set-queue-failed", ["reps": "\(p.reps)", "error": OpsLog.describe(error)], cause: error) }
                } else {
                    // Refused (it stays queued, and is reported each time it is refused), or never
                    // queued, which loses it.
                    OpsLog.fail("set-report-failed", ["reps": "\(p.reps)", "error": why,
                                                      "queued": file == nil ? "no" : "yes"])
                }
                return finish(nil)
            }
            if let f = file {
                do { try FileManager.default.removeItem(at: f) }
                catch { OpsLog.fail("set-queue-failed", ["reps": "\(p.reps)", "error": OpsLog.describe(error)], cause: error) }
            }
            guard let d = data,
                  let rows = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]],
                  let id = rows.first?["id"] as? Int else {
                // Stored, but without its id the wrist cannot edit it.
                OpsLog.fail("set-report-failed", ["reps": "\(p.reps)", "error": "no report id in the answer"])
                return finish(nil)
            }
            if p.misses > 0 {
                OpsLog.occurrence("set-report-late", ["reps": "\(p.reps)", "misses": "\(p.misses)",
                                                      "waited_s": "\(Int(Date().timeIntervalSince(p.queued)))",
                                                      "occurred_at": p.occurred_at])
            }
            finish(id)
        }.resume()
    }

    /// Correct the count — the + and − buttons.
    static func correct(reportID: Int, reps: Int) {
        guard reps > 0 else { return }
        guard let req = DataLayer.request("report?id=\(reportID)", "PATCH",
                                          json: ["corrected_reps": reps]) else {
            OpsLog.fail("set-correct-failed", ["report": "\(reportID)", "error": "no token"]); return
        }
        URLSession.shared.dataTask(with: req) { _, resp, err in
            if let why = OpsLog.failure(resp, err) {
                OpsLog.fail("set-correct-failed", ["report": "\(reportID)", "error": why], cause: err)
            }
        }.resume()
    }

    /// Remove the set — the ✕ button. The report survives, so the algorithm's original
    /// verdict is still there to learn from; only the logged set goes.
    static func remove(reportID: Int) {
        guard let req = DataLayer.request("report?id=\(reportID)", "PATCH",
                                          json: ["deleted": true]) else {
            OpsLog.fail("set-remove-failed", ["report": "\(reportID)", "error": "no token"]); return
        }
        URLSession.shared.dataTask(with: req) { _, resp, err in
            if let why = OpsLog.failure(resp, err) {
                OpsLog.fail("set-remove-failed", ["report": "\(reportID)", "error": why], cause: err)
            }
        }.resume()
    }

    /// What the watcher is currently armed to, so the watch can say whether a set it
    /// counts is actually being logged.
    ///
    /// `reachable` is false only when the request itself failed. Without it, a watch
    /// with no route to the network is indistinguishable from a watcher that was never
    /// armed — both produce nil, both read "not logging", and the lifter has no way to
    /// tell "arm it" from "your watch is offline". Those need different reactions.
    static func armedExercise(then: @escaping @Sendable (Armed?, _ reachable: Bool) -> Void) {
        // The server decides armed-ness (set_watcher_is_armed: ten minutes with no set
        // disarms it) and returns nulls when nothing is armed.
        guard let req = DataLayer.request("watcher", "POST") else {
            OpsLog.fail("watcher-read-failed", ["error": "no token"]); then(nil, false); return
        }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let why = OpsLog.failure(resp, err) {
                OpsLog.fail("watcher-read-failed", ["error": why], cause: err); then(nil, false); return
            }
            guard let d = data,
                  let rows = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]],
                  let row = rows.first else {
                OpsLog.fail("watcher-read-failed", ["error": "no row in the answer"]); then(nil, false); return
            }
            guard let ex = row["exercise"] as? String else { then(nil, true); return }
            // Bodyweight reads as "bodyweight", not "0 lb" — matching the hub.
            let w = row["weight_lbs"] as? Double
            let label = w.map { $0 == 0 ? "\(ex) · bodyweight" : "\(ex) · \(Int($0)) lb" } ?? ex
            then(Armed(label: label, exercise: ex, weight: w), true)
        }.resume()
    }
}
