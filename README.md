# Watchset

**Not built any more.** The watch feature runs as a page of the Status Hub watch app, from the
package `apps/Packages/Watchset` in JJGantt/status-hub (SessionCore beside it), because one app on the
watch can hold a workout session at a time. This repository is the standalone app it came from.

An Apple Watch app that counts weightlifting reps from wrist motion. One switch covers the
whole workout: the watch streams device motion continuously, recognises a set when one
starts, counts it live with a haptic and a spoken number per rep, closes it when it ends,
reports the count, uploads the raw recording, and goes back to watching for the next set.

The project, repo, bundle ids and targets are named `Workset`; everything a user sees says
**Watchset**, the App Store name.

## How it is built

| path | what |
|---|---|
| `Workset Watch App/` | the watch app: motion capture, workout keep-alive, feedback, upload, UI |
| `Workset/` | the iPhone app, which exists to carry the watch app (iPhone only) |
| `Packages/SessionCore/` | the session loop around the counter, as a local package with its own tests |
| `Interface/RepCounter.swiftinterface` | the public surface of the rep counter the watch app links |
| `project.yml` | XcodeGen spec; `Workset.xcodeproj` is generated from it |

- **SwiftUI** on watchOS 11 and iOS 18, Swift 6 language mode. No third-party
  dependencies beyond the counter.
- **Capture.** `CaptureManager` reads CoreMotion device motion at 100 Hz in the
  `xMagneticNorthZVertical` frame, so yaw is an absolute heading. Each sample also carries
  CoreMotion's activity classification, recorded rather than acted on.
- **Staying alive.** watchOS suspends an app on wrist-down, which would lose most of a set.
  `WorkoutKeepAlive` runs an `HKWorkoutSession` with an actively collecting
  `HKLiveWorkoutBuilder`; a session whose collection never began does not keep motion
  delivery alive.
- **Counting.** `SessionLoop` (in SessionCore; the watch's `SessionCounter`) owns pacing,
  threading, the logged sets and published state, and hands the sample stream to the
  counter's `SessionMachine`, which returns events (set committed, rep count advanced, set
  closed). The counter lives in one actor and every operation on it, counting passes, Stop
  and Discard alike, runs there in order, so a button pressed mid-pass acts on what that
  pass left instead of being overwritten by it. Passes are self-pacing: the next starts
  when the previous one finishes, so cadence follows what the hardware can do.
- **Feedback.** `Feedback` plays a haptic on every rep, a chime when a set locks on, and
  pre-rendered spoken numbers (`Numbers/n1.wav` to `n50.wav`). See `VOICE.md`.
- **Reporting.** `SetReporter` posts each finished set (reps, time, algorithm version) to the
  data layer's `workset` edge function (`DataLayer`), which stores it as a report. The exercise and weight are not chosen on the watch: they are armed
  elsewhere, and a database trigger attaches them to the report. The watch asks the server
  what is armed so it can show whether sets are being logged, and can correct or remove a
  set it reported.
  A report is written to a queue on disk before it is sent and leaves it only once the function
  answers with its row, so a set counted with no signal is stored when there is one; it is sent
  again after each new set and whenever the app comes to the front, and the function answers a
  resend it already stored with the stored row.
- **Recordings.** `CaptureUploader` saves every recognised set as a CSV and uploads it to a
  storage bucket, queueing on disk and retrying when there is no connection.
- **Manual entry.** Sets the wrist cannot see (leg press, seated movements) are entered on
  the crown and go through the same reporting path.

## Failure reporting

Every failure reaches the ops responder (health `responder/README.md`) as service `client/workset`.
`OpsLog.fail(event, fields)` writes a line to an outbox on disk and sends it to the `workset`
function's `log` route with the device token; the function forwards it with the responder's token
(data-layer `supabase/functions/workset/ops.mjs`, which says which lines count) and answers 204 only
once the responder took it, so the line stays in the outbox until then. `OpsLog.occurrence` is a
failure the app outlasted (`set-report-late`: a report stored only on a later attempt), counted
rather than raised.

Every failure carries a `CrashReport` (`Workset Watch App/Services/CrashReport.swift`, a copy of the one in health
`responder/report/ios`, edited there): the chain of errors, the file and line, and the last steps before it, never
anything a person wrote. A crash of the watch app is sent at the next launch as `app-ended`, with its steps and no stack,
when it was in front or had not finished starting; an exception is `app-crash`, with the stack of where it was thrown.
There is no signal handler, because a real watch ends an app the moment it asks to handle a crash signal, and
watchOS reports no hangs (health `responder/README.md` § Crash reports).

What reports: a set report refused or with no id in its answer, one that could not be queued, and an
unreadable queue file (`set-report-failed`, `set-queue-failed`, `set-queue-unreadable`); a failed
count correction or removal (`set-correct-failed`, `set-remove-failed`); a failed watcher read; a
recording that could not be queued or was refused (`capture-queue-failed`, `capture-upload-failed`);
a rep sound that would not load or play (`rep-sound-failed`); the workout keep-alive's authorization,
start, session and end failures (`workout-…-failed`); device motion being unavailable. A request that
found no connection is not reported by itself: the queue holds it. A `HTTP 500` is reported by the
function when it answers one, so the app's line for it is dropped there.

## Building

```bash
brew install xcodegen
xcodegen generate
xcodebuild -project Workset.xcodeproj -scheme Workset -destination 'generic/platform=iOS' build
```

Building needs read access to the counter package, which Swift Package Manager fetches
over SSH, and `Config/Secrets.xcconfig` (gitignored; copy `Config/Secrets.xcconfig.example`),
which holds the watch's device token. Without that file the build fails. Release and TestFlight steps are in `STATE.md`.

## Tests

```bash
cd Packages/SessionCore && swift test
```

SessionCore is tested against a scripted counter: a set found, counted, closed and logged
once; a rejected detection; manual entry; wrist edits; and Stop or Discard landing in the
middle of a counting pass. It does not depend on the private counter, so CI
(`.github/workflows/tests.yml`) runs it on every push.

## Algorithms

The rep counter is kept in a private package. This repository contains the interface the app calls it through.
