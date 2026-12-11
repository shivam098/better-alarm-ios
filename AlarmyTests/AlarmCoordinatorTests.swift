import XCTest
import AlarmyCore
@testable import WakeUpKid

@MainActor
final class AlarmCoordinatorTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: directory)
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// The whole minute before now: an alarm that has just rung.
    private var justRang: Date {
        Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 - 60)
    }

    /// Writes alarms as an earlier run left them. `AlarmStore.upsert` stamps
    /// `updatedAt` with the current time; this keeps when each alarm was set.
    private func seed(_ alarms: [Alarm]) throws -> AlarmStore {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(alarms).write(to: directory.appendingPathComponent("alarms.json"))
        return AlarmStore(directory: directory)
    }

    private func fixture(_ alarm: Alarm) async -> (AlarmCoordinator, AlarmStore, TestScheduler, String) {
        let store = AlarmStore(directory: directory)
        await store.upsert(alarm)
        let scheduler = TestScheduler()
        let coordinator = AlarmCoordinator(store: store, scheduler: scheduler)
        await coordinator.bootstrap()
        let key = OccurrenceKey.make(alarmID: alarm.id, fireDate: Date(), calendar: .current)
        return (coordinator, store, scheduler, key)
    }

    func testSnoozeCountAndShorteningSurviveRelaunchAndHistoryClear() async throws {
        let alarm = Alarm(snooze: SnoozeSettings(duration: 9, limit: 2, escalating: true),
                          missionGuard: MissionGuardSettings(isEnabled: false))
        let (first, store, scheduler, key) = await fixture(alarm)
        await first.handleStartMission(occurrenceKey: key)
        await first.requestSnooze()
        XCTAssertNil(first.session)
        await store.deleteAllHistory()

        let restoredStore = AlarmStore(directory: directory)
        let restored = AlarmCoordinator(store: restoredStore, scheduler: scheduler)
        await restored.bootstrap()
        await restored.handleStartMission(occurrenceKey: "\(key)#snooze1")
        XCTAssertEqual(restored.session?.snoozeCount, 1)
        let before = Date()
        await restored.requestSnooze()
        let pending = await restoredStore.allSnoozes()
        XCTAssertEqual(pending.first?.round, 2)
        XCTAssertEqual(try XCTUnwrap(pending.first).fireDate.timeIntervalSince(before), 300, accuracy: 3)
        await restored.handleStartMission(occurrenceKey: "\(key)#snooze2")
        await restored.requestSnooze()
        XCTAssertEqual(restored.session?.snoozeCount, 2)
        XCTAssertNotNil(restored.session)
    }

    func testMissionBeforeSnoozeDoesNotCompleteAlarmOrLoseGuard() async {
        let alarm = Alarm(snooze: SnoozeSettings(costsMission: true))
        let (coordinator, store, scheduler, key) = await fixture(alarm)
        await coordinator.handleStartMission(occurrenceKey: key)
        await coordinator.requestSnooze()
        XCTAssertEqual(coordinator.session?.snoozeAfterMission, true)
        XCTAssertNotNil(coordinator.session)
        await coordinator.completeMission()
        XCTAssertNil(coordinator.session)
        let outcome = await store.occurrence(key: key)
        XCTAssertEqual(outcome?.outcome, .snoozed)
        XCTAssertEqual(outcome?.snoozeCount, 1)
        let requests = await scheduler.allRequests()
        XCTAssertTrue(requests.contains { $0.occurrenceKey == "\(key)#snooze1#wd0" || $0.occurrenceKey == "\(key)#snooze1#wd1" })
    }

    func testFailedSnoozeKeepsSessionAndOriginalGuardActive() async {
        let (coordinator, store, scheduler, key) = await fixture(Alarm())
        await coordinator.handleStartMission(occurrenceKey: key)
        let before = await scheduler.allRequests()
        await scheduler.setFailure(true)
        await coordinator.requestSnooze()
        XCTAssertNotNil(coordinator.session)
        XCTAssertEqual(coordinator.session?.snoozeCount, 0)
        let pending = await store.allSnoozes()
        XCTAssertTrue(pending.isEmpty)
        let after = await scheduler.allRequests()
        XCTAssertEqual(Set(before.map(\.id)), Set(after.map(\.id)))
    }

    func testPartiallyScheduledSnoozeIsRolledBackWithoutDroppingGuard() async {
        let (coordinator, store, scheduler, key) = await fixture(Alarm())
        let originalIDs = await scheduler.pendingIdentifiers()
        await coordinator.handleStartMission(occurrenceKey: key)
        await scheduler.setPartialFailure(true)
        await coordinator.requestSnooze()
        let remainingIDs = await scheduler.pendingIdentifiers()
        let pending = await store.allSnoozes()
        XCTAssertEqual(remainingIDs, originalIDs)
        XCTAssertTrue(pending.isEmpty)
        XCTAssertNotNil(coordinator.session)
        XCTAssertNotNil(coordinator.banner)
    }

    func testWakeCheckSurvivesHistoryClearAndStopAndCancelsOnlyOnConfirmation() async throws {
        let alarm = Alarm(wakeCheck: WakeCheckSettings(isEnabled: true))
        let (coordinator, store, scheduler, key) = await fixture(alarm)
        await coordinator.handleStartMission(occurrenceKey: key)
        await coordinator.completeMission()
        let checks = await store.allWakeChecks()
        let check = try XCTUnwrap(checks.first)
        let scheduled = await scheduler.allRequests()
        XCTAssertTrue(scheduled.contains { $0.occurrenceKey == check.reAlarmKey })
        await coordinator.clearHistory()
        let restored = AlarmStore(directory: directory)
        let restoredChecks = await restored.allWakeChecks()
        XCTAssertEqual(restoredChecks.map(\.id), checks.map(\.id))
        XCTAssertEqual(restoredChecks.first?.alarm.mission, check.alarm.mission)
        XCTAssertEqual(try XCTUnwrap(restoredChecks.first).deadline.timeIntervalSince(check.deadline), 0, accuracy: 1)
        await coordinator.handleStopPressed(occurrenceKey: check.checkKey)
        let afterStop = await store.allWakeChecks()
        XCTAssertEqual(afterStop, checks)
        await coordinator.handleStartMission(occurrenceKey: check.checkKey)
        XCTAssertNotNil(coordinator.session, "Opening the app is not confirmation")
        await coordinator.completeMission()
        let afterConfirmation = await store.allWakeChecks()
        XCTAssertTrue(afterConfirmation.isEmpty)
        let remaining = await scheduler.allRequests()
        XCTAssertFalse(remaining.contains { $0.occurrenceKey == check.reAlarmKey })
    }

    func testSnoozeWatchdogCannotBeSnoozedAgain() async {
        let (coordinator, _, _, key) = await fixture(Alarm())
        await coordinator.handleStartMission(occurrenceKey: "\(key)#snooze1#wd1")
        await coordinator.requestSnooze()
        XCTAssertEqual(coordinator.session?.snoozeCount, 1)
        XCTAssertNotNil(coordinator.session)
    }

    func testWatchdogDoesNotRestartAnAlreadyActiveMission() async {
        let (coordinator, _, _, key) = await fixture(Alarm())
        await coordinator.handleStartMission(occurrenceKey: key)
        let initialID = coordinator.session?.id
        await coordinator.handleStartMission(occurrenceKey: "\(key)#wd1")
        XCTAssertEqual(coordinator.session?.id, initialID)
        XCTAssertEqual(coordinator.session?.state, .missionActive)
    }

    func testFailedWakeSchedulingDoesNotCancelOriginalGuardOrReportCompletion() async {
        let alarm = Alarm(wakeCheck: WakeCheckSettings(isEnabled: true))
        let (coordinator, store, scheduler, key) = await fixture(alarm)
        await coordinator.handleStartMission(occurrenceKey: key)
        let before = await scheduler.allRequests()
        await scheduler.setFailure(true)
        await coordinator.completeMission()
        XCTAssertNotNil(coordinator.session)
        let outcome = await store.occurrence(key: key)
        XCTAssertNil(outcome?.outcome)
        let checks = await store.allWakeChecks()
        XCTAssertTrue(checks.isEmpty)
        let after = await scheduler.allRequests()
        XCTAssertEqual(Set(before.map(\.id)), Set(after.map(\.id)))
    }

    func testWakeRequestsUseIndependentDeadlineAndBackupWithoutSnooze() {
        let alarm = Alarm(audioOptions: AlarmAudioOptions(backupSoundID: "siren"),
                          wakeCheck: WakeCheckSettings(isEnabled: true))
        let check = PendingWakeCheck(parentKey: "root", alarm: alarm, completedAt: Date())
        let requests = AlarmRequestBuilder().requests(for: check)
        XCTAssertEqual(requests.map(\.fireDate), [check.checkAt, check.deadline])
        XCTAssertEqual(requests.last?.soundID, "siren")
        XCTAssertTrue(requests.allSatisfy { !$0.allowSnooze })
        XCTAssertEqual(requests.last?.mission, alarm.mission)
    }

    func testReconcilePreservesUnfinishedGuardAfterStop() async throws {
        let calendar = Calendar.current
        let fired = try XCTUnwrap(calendar.date(byAdding: .minute, value: -1, to: Date()))
        let parts = calendar.dateComponents([.hour, .minute], from: fired)
        let alarm = Alarm(hour: try XCTUnwrap(parts.hour), minute: try XCTUnwrap(parts.minute),
                          updatedAt: fired.addingTimeInterval(-3600))
        let store = try seed([alarm])
        let scheduler = TestScheduler()
        let coordinator = AlarmCoordinator(store: store, scheduler: scheduler)
        await coordinator.bootstrap()
        let requests = AlarmRequestBuilder().requests(for: alarm, firingAt: fired)
        await store.setScheduledKeys(Set(requests.map(\.occurrenceKey)))
        try await scheduler.schedule(requests)
        let key = requests[0].occurrenceKey
        await coordinator.handleStopPressed(occurrenceKey: key)
        await coordinator.reconcile()
        let after = await scheduler.allRequests()
        for request in requests where request.role.isWatchdog && request.fireDate > Date() {
            XCTAssertTrue(after.contains { $0.id == request.id })
        }
    }

    func testBundledTonesAreAvailableForInAppPlayback() {
        let bundle = Bundle(for: AlarmCoordinator.self)
        for sound in SoundLibrary.all {
            let stem = (sound.fileName as NSString).deletingPathExtension
            XCTAssertNotNil(bundle.url(forResource: stem, withExtension: "wav"), sound.fileName)
        }
    }

    func testAdjacentWatchdogAndSnoozeKeysHaveDistinctStableIdentifiers() {
        let root = "01234567-89AB-CDEF-0123-456789ABCDEF-20261118-0700"
        let keys = [root] + (1...6).flatMap { round in
            ["\(root)#snooze\(round)"] + (1...6).map { "\(root)#snooze\(round)#wd\($0)" }
        }
        let ids = keys.map(SystemAlarmRequest.identifier(for:))
        XCTAssertEqual(Set(ids).count, keys.count)
        XCTAssertEqual(ids, keys.map(SystemAlarmRequest.identifier(for:)))
        XCTAssertNotEqual(SystemAlarmRequest.identifier(for: root), SystemAlarmRequest.legacyIdentifier(for: root))
    }

    func testLegacyTimerIsRemovedOnlyAfterReplacementSchedules() async throws {
        let (coordinator, _, scheduler, _) = await fixture(Alarm())
        let requests = await scheduler.allRequests()
        let primary = try XCTUnwrap(requests.first { $0.role == .primary })
        let legacyID = SystemAlarmRequest.legacyIdentifier(for: primary.occurrenceKey)
        await scheduler.seedLegacy(primary)
        await scheduler.setFailure(true)
        await coordinator.reconcile()
        let failedIDs = await scheduler.pendingIdentifiers()
        XCTAssertTrue(failedIDs.contains(legacyID))
        await scheduler.setFailure(false)
        await coordinator.reconcile()
        let migratedIDs = await scheduler.pendingIdentifiers()
        XCTAssertFalse(migratedIDs.contains(legacyID))
        XCTAssertTrue(migratedIDs.contains(primary.id))
    }

    // MARK: - Permission

    func testSavingTheFirstAlarmAsksForAlarmPermissionAndThenSchedulesIt() async {
        let scheduler = TestScheduler()
        await scheduler.setAuthorization(.notDetermined, afterPrompt: .authorized)
        let coordinator = AlarmCoordinator(store: AlarmStore(directory: directory), scheduler: scheduler)
        await coordinator.bootstrap()

        let alarm = Alarm(hour: 6, minute: 45)
        await coordinator.save(alarm)

        let prompts = await scheduler.authorizationPrompts
        XCTAssertEqual(prompts, 1)
        let scheduled = await scheduler.allRequests()
        XCTAssertTrue(scheduled.contains { $0.alarmID == alarm.id && $0.role == .primary })
    }

    func testPermissionTurnedOnInSettingsIsPickedUpWithoutRelaunching() async {
        let scheduler = TestScheduler()
        await scheduler.setAuthorization(.denied)
        let coordinator = AlarmCoordinator(store: AlarmStore(directory: directory), scheduler: scheduler)
        await coordinator.bootstrap()
        let alarm = Alarm(hour: 6, minute: 45)
        await coordinator.save(alarm)
        var scheduled = await scheduler.allRequests()
        XCTAssertTrue(scheduled.isEmpty)

        await scheduler.setAuthorization(.authorized)
        await coordinator.appBecameActive()

        scheduled = await scheduler.allRequests()
        XCTAssertTrue(scheduled.contains { $0.alarmID == alarm.id && $0.role == .primary })
        XCTAssertTrue(coordinator.reliabilityIssues.isEmpty)
    }

    // MARK: - Lock Screen Stop and the app not running

    func testLockScreenStopFromAColdLaunchKeepsTheGuardAndPlansTheWeekAhead() async throws {
        let utc = self.utc
        let fired = justRang
        let parts = utc.dateComponents([.hour, .minute], from: fired)
        let alarm = Alarm(hour: try XCTUnwrap(parts.hour), minute: try XCTUnwrap(parts.minute),
                          repeatDays: Set(Weekday.allCases))
        let store = try seed([alarm])
        let scheduler = TestScheduler()
        // An earlier run left only this firing and its chain on the system's timers.
        let firing = AlarmRequestBuilder(calendar: utc).requests(for: alarm, firingAt: fired)
        try await scheduler.schedule(firing)
        await store.setScheduledKeys(Set(firing.map(\.occurrenceKey)))

        // The system launches the app in the background only to run StopAlarmIntent:
        // no scene, no `bootstrap`.
        let coldLaunch = AlarmCoordinator(store: store, scheduler: scheduler, calendar: { utc })
        await coldLaunch.handleStopPressed(occurrenceKey: firing[0].occurrenceKey)

        let after = await scheduler.allRequests()
        let now = Date()
        for request in firing where request.role.isWatchdog && request.fireDate > now {
            XCTAssertTrue(after.contains { $0.id == request.id }, "Stop must leave Mission Guard armed")
        }
        let upcoming = after.filter { $0.role == .primary && $0.fireDate > now }
        XCTAssertEqual(upcoming.count, 7, "every day of the coming week must already be on the system's timers")
        let outcome = await store.occurrence(key: firing[0].occurrenceKey)
        XCTAssertEqual(outcome?.outcome, .dismissedUnverified)
    }

    func testOneTimeAlarmStoppedWithoutItsMissionDoesNotRingAgainTomorrow() async throws {
        let calendar = Calendar.current
        let soon = try XCTUnwrap(calendar.date(byAdding: .minute, value: 5, to: Date()))
        let parts = calendar.dateComponents([.hour, .minute], from: soon)
        let alarm = Alarm(hour: try XCTUnwrap(parts.hour), minute: try XCTUnwrap(parts.minute))
        let (coordinator, _, scheduler, _) = await fixture(alarm)
        let planned = await scheduler.allRequests()
        let firing = try XCTUnwrap(planned.first { $0.alarmID == alarm.id && $0.role == .primary })

        // Two hours later: it rang, was stopped from the Lock Screen and the
        // guard window ran out, but the mission was never completed.
        await coordinator.reconcile(now: firing.fireDate.addingTimeInterval(2 * 3600))

        let remaining = await scheduler.allRequests()
        XCTAssertFalse(remaining.contains { $0.alarmID == alarm.id }, "a one-time alarm rings once")
        XCTAssertEqual(coordinator.alarms.first { $0.id == alarm.id }?.isEnabled, false)
    }

    func testOpeningTheAppWhileAnAlarmRingsShowsTheMissionInsteadOfSilencingIt() async throws {
        let utc = self.utc
        let fired = justRang
        let parts = utc.dateComponents([.hour, .minute], from: fired)
        let alarm = Alarm(hour: try XCTUnwrap(parts.hour), minute: try XCTUnwrap(parts.minute),
                          repeatDays: Set(Weekday.allCases))
        let store = try seed([alarm])
        let scheduler = TestScheduler()
        let firing = AlarmRequestBuilder(calendar: utc).requests(for: alarm, firingAt: fired)
        try await scheduler.schedule(firing)
        await store.setScheduledKeys(Set(firing.map(\.occurrenceKey)))
        await scheduler.setAlerting([firing[0].id])

        // Launched from the Home Screen icon, not from the alert.
        let coordinator = AlarmCoordinator(store: store, scheduler: scheduler, calendar: { utc })
        await coordinator.bootstrap()

        XCTAssertEqual(coordinator.session?.occurrenceKey, firing[0].occurrenceKey)
        let pending = await scheduler.pendingIdentifiers()
        XCTAssertTrue(pending.contains(firing[0].id), "reconciliation must not cancel a ringing alarm")
    }

    // MARK: - Reconciliation

    func testDeletedAlarmIsCancelledEvenWhenAnotherAlarmFailsToSchedule() async {
        let keep = Alarm(name: "Keep", hour: 6, minute: 0)
        let doomed = Alarm(name: "Doomed", hour: 8, minute: 30, repeatDays: Weekday.weekdays)
        let (coordinator, _, scheduler, _) = await fixture(keep)
        await coordinator.save(doomed)
        var scheduled = await scheduler.allRequests()
        XCTAssertTrue(scheduled.contains { $0.alarmID == doomed.id })

        await scheduler.setFailure(true)
        await coordinator.delete(doomed)

        scheduled = await scheduler.allRequests()
        XCTAssertFalse(scheduled.contains { $0.alarmID == doomed.id }, "a deleted alarm must never ring")
        XCTAssertNotNil(coordinator.banner)
    }

    func testOverlappingReconcilesNeverLoseTrackOfAnAlarm() async throws {
        let (coordinator, _, scheduler, _) = await fixture(Alarm(name: "First", hour: 6, minute: 0))
        let second = Alarm(name: "Second", hour: 9, minute: 15)

        await scheduler.delayNextSchedule(by: .milliseconds(300))
        async let slowPass: Void = coordinator.reconcile()
        try await Task.sleep(for: .milliseconds(50))
        await coordinator.save(second)
        await slowPass
        await coordinator.delete(second)

        let remaining = await scheduler.allRequests()
        XCTAssertFalse(remaining.contains { $0.alarmID == second.id })
    }

    func testTimeZoneChangeKeepsTheLocalAlarmTimeWithoutDuplicates() async throws {
        var zone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let scheduler = TestScheduler()
        let coordinator = AlarmCoordinator(store: AlarmStore(directory: directory), scheduler: scheduler, calendar: {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            return calendar
        })
        await coordinator.bootstrap()
        let alarm = Alarm(hour: 7, minute: 0, repeatDays: Set(Weekday.allCases))
        await coordinator.save(alarm)

        zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        await coordinator.reconcile()

        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = zone
        let primaries = await scheduler.allRequests().filter { $0.alarmID == alarm.id && $0.role == .primary }
        XCTAssertFalse(primaries.isEmpty)
        for primary in primaries {
            XCTAssertEqual(newYork.dateComponents([.hour, .minute], from: primary.fireDate), DateComponents(hour: 7, minute: 0))
        }
        XCTAssertEqual(Set(primaries.map { newYork.startOfDay(for: $0.fireDate) }).count, primaries.count,
                       "one 07:00 per day, no leftovers from London")
    }
}

private actor TestScheduler: SystemAlarmScheduling {
    private var requests: [UUID: SystemAlarmRequest] = [:]
    private var fails = false
    private var failsAfterFirst = false
    private var status: SystemAlarmAuthorization = .authorized
    private var statusAfterPrompt: SystemAlarmAuthorization = .authorized
    private var alerting: Set<UUID> = []
    private var nextScheduleDelay: Duration?
    private(set) var authorizationPrompts = 0
    func setFailure(_ value: Bool) { fails = value }
    func setPartialFailure(_ value: Bool) { failsAfterFirst = value }
    func setAuthorization(_ value: SystemAlarmAuthorization, afterPrompt: SystemAlarmAuthorization = .authorized) {
        status = value
        statusAfterPrompt = afterPrompt
    }
    func setAlerting(_ ids: Set<UUID>) { alerting = ids }
    func delayNextSchedule(by delay: Duration) { nextScheduleDelay = delay }
    func allRequests() -> [SystemAlarmRequest] { Array(requests.values) }
    func seedLegacy(_ request: SystemAlarmRequest) {
        requests = [SystemAlarmRequest.legacyIdentifier(for: request.occurrenceKey): request]
    }
    func authorizationStatus() async -> SystemAlarmAuthorization { status }
    func requestAuthorization() async -> SystemAlarmAuthorization {
        authorizationPrompts += 1
        if status == .notDetermined { status = statusAfterPrompt }
        return status
    }
    func schedule(_ values: [SystemAlarmRequest]) async throws {
        if let delay = nextScheduleDelay {
            nextScheduleDelay = nil
            try await Task.sleep(for: delay)
        }
        if fails { throw SystemAlarmError.schedulingFailed("Test failure") }
        for request in values {
            requests[request.id] = request
            if failsAfterFirst { throw SystemAlarmError.schedulingFailed("Partial test failure") }
        }
    }
    func cancel(ids: [UUID]) async { for id in ids { requests[id] = nil } }
    func stopRinging(id: UUID) async { alerting.remove(id) }
    func pendingIdentifiers() async -> Set<UUID> { Set(requests.keys) }
    func alertingIdentifiers() async -> Set<UUID> { alerting }
    nonisolated func events() -> AsyncStream<SystemAlarmEvent> { AsyncStream { $0.finish() } }
}
