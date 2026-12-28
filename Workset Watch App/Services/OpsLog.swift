import Foundation
import os

/// The app's failures, on their way to the ops responder. Every way a set, a report edit, a
/// recording, the rep sounds or the workout keep-alive did not happen goes through `fail`.
///
/// Lines go to the `workset` function's `log` route with the device token the app already holds;
/// the function decides which are failures and forwards them (data-layer
/// `supabase/functions/workset/ops.mjs`). A line is written to an outbox on disk before it is sent
/// and leaves only when the function answers 204, which it gives only once the responder took the
/// batch, so a failure in the gym, where there is no signal, is reported when there is one.
enum OpsLog {

    /// A failure: reported as an error, with the errors under `cause`, this file and line, and the last steps
    /// before it (CrashReport).
    static func fail(_ event: String, _ fields: [String: String] = [:], cause: Error? = nil,
                     file: String = #fileID, line: Int = #line) {
        add(event, fields.merging(["level": "error"]) { _, b in b }, .failure(cause, file: file, line: line))
    }

    /// How an earlier run ended (`CrashReport.start`): a crash, or stopping in front with nothing said.
    static func ended(_ r: CrashReport) { add("app-\(r.kind)", ["level": "error"], r) }

    /// A failure the app outlasted by itself (a set report that went through only on a later
    /// attempt): counted at the responder rather than raised.
    static func occurrence(_ event: String, _ fields: [String: String] = [:]) {
        add(event, fields.merging(["level": "warn"]) { _, b in b })
    }

    /// A request's outcome as a failure description, or nil when it succeeded (2xx, or one of `ok`).
    static func failure(_ resp: URLResponse?, _ err: Error?, ok: Set<Int> = []) -> String? {
        if let err { return String(describing: err).prefix(120).description }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        CrashReport.step("request", code)
        return (200..<300).contains(code) || ok.contains(code) ? nil : "HTTP \(code)"
    }

    static func describe(_ error: Error) -> String { String(describing: error).prefix(120).description }

    // MARK: - Outbox

    /// What the function's `log` route takes in one batch (ops.mjs `MAX_LINES`).
    private static let batch = 50
    /// Lines kept while nothing can be sent. Past it the oldest go, and how many is reported with
    /// the next batch, so an overflow is itself a failure the responder sees.
    private static let cap = 500

    /// A line's fields, and what the app knew when it was written.
    private struct Line: Codable {
        var fields: [String: String]
        var diagnostic: CrashReport?
        var json: [String: Any] {
            var out: [String: Any] = fields
            if let diagnostic { out["diagnostic"] = diagnostic.json }
            return out
        }
        init(_ fields: [String: String], _ diagnostic: CrashReport? = nil) { self.fields = fields; self.diagnostic = diagnostic }
        init(from d: Decoder) throws {
            // A build before this one kept a line as its fields alone.
            if let old = try? d.singleValueContainer().decode([String: String].self) { self.init(old); return }
            let c = try d.container(keyedBy: CodingKeys.self)
            self.init(try c.decode([String: String].self, forKey: .fields), try c.decodeIfPresent(CrashReport.self, forKey: .diagnostic))
        }
    }

    private struct Outbox: Codable {
        var lines: [Line] = []
        var dropped = 0
    }

    private struct State {
        var sending = false
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    /// Every read and write of the outbox file, so a line added mid-send is never overwritten.
    private static let file = OSAllocatedUnfairLock(initialState: ())

    private static var url: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true)
            .appendingPathComponent("ops-outbox.json")
    }

    private static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""

    private static func add(_ event: String, _ fields: [String: String], _ diagnostic: CrashReport? = nil) {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = fields.merging(["ev": event, "t": iso.string(from: Date()), "build": build]) { a, _ in a }
        print("[ops] \(event) \(fields)")
        file.withLock { _ in
            var box = read()
            box.lines.append(Line(line, diagnostic))
            if box.lines.count > cap {
                box.dropped += box.lines.count - cap
                box.lines.removeFirst(box.lines.count - cap)
            }
            write(box)
        }
        flush()
    }

    /// Send what the outbox holds, a batch at a time, until it is empty or a batch is refused.
    /// Called after every new line and whenever the app comes to the front.
    static func flush() {
        let start = state.withLock { s -> Bool in
            if s.sending { return false }
            s.sending = true
            return true
        }
        guard start else { return }
        sendNext()
    }

    private static func sendNext() {
        let (lines, dropped) = file.withLock { _ -> ([Line], Int) in
            let box = read()
            return (Array(box.lines.prefix(batch)), box.dropped)
        }
        let overflow = dropped > 0 && lines.count < batch
        let payload = lines.map(\.json) + (overflow
            ? [["ev": "ops-outbox-overflowed", "level": "error", "dropped": "\(dropped)", "build": build]]
            : [])
        guard !payload.isEmpty else {
            done()
            // A line added between the read above and `done` found a send in progress and left it to
            // this one.
            if file.withLock({ _ in !read().lines.isEmpty }) { flush() }
            return
        }
        guard let body = try? JSONSerialization.data(withJSONObject: ["lines": payload]),
              let req = DataLayer.request("log", "POST", body: body) else { return done() }
        URLSession.shared.dataTask(with: req) { _, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            // 400 is a batch the function cannot read, and it would refuse it on every flush, holding
            // back every line behind it. Anything else (no connection, the responder down: 502) is kept.
            guard err == nil, code == 204 || code == 400 else {
                print("[ops] outbox not sent: \(failure(resp, err) ?? "HTTP \(code)")")
                return done()
            }
            file.withLock { _ in
                var box = read()
                box.lines.removeFirst(min(lines.count, box.lines.count))
                if overflow { box.dropped -= min(dropped, box.dropped) }
                write(box)
            }
            sendNext()
        }.resume()
    }

    private static func done() { state.withLock { $0.sending = false } }

    private static func read() -> Outbox {
        guard let u = url, let d = try? Data(contentsOf: u),
              let box = try? JSONDecoder().decode(Outbox.self, from: d) else { return Outbox() }
        return box
    }

    private static func write(_ box: Outbox) {
        guard let u = url else { return }
        do { try JSONEncoder().encode(box).write(to: u, options: .atomic) }
        catch { print("[ops] outbox not written: \(error)") }
    }
}
