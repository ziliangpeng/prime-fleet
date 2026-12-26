import Foundation
import Testing
@testable import FleetCore

final class TimingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    private var scheduled: [(ContinuousClock.Instant, @Sendable () -> Void)] = []
    private(set) var scheduleCount = 0

    var clock: ConversationTimingClock {
        .init(now: { self.lock.withLock { self.instant } }, after: { seconds, action in
            self.lock.withLock {
                self.scheduleCount += 1
                self.scheduled.append((self.instant + .seconds(seconds), action))
            }
        })
    }

    func advance(_ duration: Duration) {
        let due = lock.withLock {
            instant += duration
            let due = scheduled.filter { $0.0 <= instant }.map(\.1)
            scheduled.removeAll { $0.0 <= instant }
            return due
        }
        due.forEach { $0() }
    }
}

@Suite("Conversation timing")
struct ConversationTimingTests {
    @Test(arguments: [AttachPhase.discovery, .attachResponse, .snapshotStream, .mainResume])
    @MainActor func slowAttemptRecordsTheCurrentPhaseWhileMainIsBlocked(phase: AttachPhase) {
        let time = TimingClock()
        let metrics = DaemonRPCMetrics()
        let trace = AttachTrace(metrics: metrics, trigger: .selection, clock: time.clock)
        trace.end(.queueWait)
        trace.begin(phase, round: phase == .discovery ? .first : nil)
        // Synchronously occupy MainActor while the utility worker fires the timer.
        DispatchQueue.global(qos: .utility).sync { time.advance(.seconds(5)) }
        #expect(metrics.snapshot().slowDataPoint(phase: phase, trigger: .selection)?.count == 1)
        time.advance(.seconds(20))
        trace.cancel()
        trace.end(phase, round: phase == .discovery ? .first : nil)
        let after = metrics.snapshot()
        #expect(after.slowDataPoint(phase: phase, trigger: .selection)?.count == 1)
        #expect(after.attachDataPoint(phase: .total, trigger: .selection, outcome: .cancelled)?.sumSeconds == 25)
        #expect(after.attachDataPoint(phase: phase, trigger: .selection,
                                     round: phase == .discovery ? .first : nil, outcome: .ok) == nil)
    }

    @Test func completedAttemptDoesNotBecomeSlowAndEachPhaseRecordsOnce() {
        let time = TimingClock()
        let metrics = DaemonRPCMetrics()
        let trace = AttachTrace(metrics: metrics, trigger: .userRetry, clock: time.clock)
        trace.end(.queueWait)
        trace.begin(.attachResponse)
        time.advance(.seconds(1))
        trace.transition(from: .attachResponse, to: .snapshotStream)
        time.advance(.seconds(1))
        trace.transition(from: .snapshotStream, to: .mainResume)
        time.advance(.seconds(1))
        trace.beginLoad()
        time.advance(.milliseconds(1900))
        trace.end(.load)
        trace.installed()
        trace.installed()
        time.advance(.seconds(1))
        trace.end(.present)
        trace.end(.present)
        trace.end(.postAttach)
        trace.cancel()
        let snapshot = metrics.snapshot()
        #expect(snapshot.slowDataPoints.isEmpty)
        #expect(Set(snapshot.attachDataPoints.map(\.key.phase)) == [
            .queueWait, .attachResponse, .snapshotStream, .mainResume, .load, .total, .present, .postAttach,
        ])
        #expect(snapshot.attachDataPoints.allSatisfy { $0.count == 1 && $0.key.outcome == .ok })
        #expect(snapshot.attachDataPoint(phase: .total, trigger: .userRetry, outcome: .ok)?.sumSeconds == 4.9)
    }

    @Test(arguments: [AttachPhase.discovery, .socketConnect, .hello, .attachResponse, .snapshotStream])
    func timeoutSettlesPhaseAndTotalAndIgnoresLateCompletion(phase: AttachPhase) {
        let time = TimingClock()
        let metrics = DaemonRPCMetrics()
        let trace = AttachTrace(metrics: metrics, trigger: .roster, clock: time.clock)
        let round: ConnectRound? = [.discovery, .socketConnect, .hello].contains(phase) ? .first : nil
        trace.end(.queueWait)
        trace.begin(phase, round: round)
        time.advance(.seconds(10))
        trace.fail(.timeout)
        trace.end(phase, round: round)
        trace.beginLoad()
        trace.installed()
        let snapshot = metrics.snapshot()
        #expect(snapshot.attachDataPoint(phase: phase, trigger: .roster, round: round, outcome: .timeout)?.count == 1)
        #expect(snapshot.attachDataPoint(phase: .total, trigger: .roster, outcome: .timeout)?.count == 1)
        #expect(snapshot.attachDataPoints.count == 3)
    }

    @Test func wakeHasSeparateSlowCounterAndNoAttachTotal() {
        let time = TimingClock()
        let metrics = DaemonRPCMetrics()
        let wake = AttachTrace(metrics: metrics, trigger: .wake, clock: time.clock, wakeOnly: true)
        time.advance(.seconds(5))
        wake.finishWake()
        #expect(metrics.snapshot().slowDataPoint(phase: .wake, trigger: .wake)?.count == 1)
        #expect(metrics.snapshot().attachDataPoints.isEmpty)
    }

    @Test(arguments: [SelectionResult.transcript, .empty, .offlineIdle])
    @MainActor func selectionSeparatesInstallAndPresentation(result: SelectionResult) {
        let time = TimingClock()
        let metrics = DaemonRPCMetrics()
        let selection = SelectionTiming(metrics: metrics, clock: time.clock, start: .launch)
        time.advance(.seconds(2))
        selection.installed(result)
        #expect(metrics.snapshot().selectionDataPoint(phase: .visibleTotal, start: .launch, result: result, outcome: .ok) == nil)
        time.advance(.seconds(1))
        selection.presented()
        selection.presented()
        let snapshot = metrics.snapshot()
        #expect(snapshot.selectionDataPoint(phase: .liveTotal, start: .launch, result: result, outcome: .ok)?.sumSeconds
                == (result == .offlineIdle ? nil : 2))
        #expect(snapshot.selectionDataPoint(phase: .visibleTotal, start: .launch, result: result, outcome: .ok)?.sumSeconds == 3)
        #expect(snapshot.selectionDataPoints.allSatisfy { $0.count == 1 })
    }
}
