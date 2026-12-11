import Foundation
import Combine
import AlarmyCore

/// A firing that is happening right now.
struct RingingSession: Identifiable, Equatable {
    let id: UUID
    let occurrenceKey: String
    let alarm: Alarm
    var mission: MissionConfig
    var state: AlarmState
    var snoozeCount: Int
    var missionSatisfied: Bool
    var snoozeAfterMission = false
    var startedAt: Date
    var substitutedFrom: MissionType?
    var lastMessage: String?

    var rootKey: String { AlarmStore.rootKey(of: occurrenceKey) }

    var context: AlarmStateContext {
        AlarmStateContext(
            snooze: alarm.snooze,
            snoozeCount: snoozeCount,
            missionType: mission.type,
            missionSatisfied: missionSatisfied,
            snoozeAfterMission: snoozeAfterMission
        )
    }
}

/// The single place where alarm logic, the operating system and the UI meet.
///
/// It owns no rules of its own: every decision is delegated to `AlarmyCore`'s
/// pure reducer, and this type only performs the resulting effects. That keeps
/// the interesting behaviour unit-testable without a device.
@MainActor
final class AlarmCoordinator: ObservableObject {

    static let shared = AlarmCoordinator()

    @Published private(set) var alarms: [Alarm] = []
    @Published private(set) var occurrences: [AlarmOccurrence] = []
    @Published private(set) var authorization: SystemAlarmAuthorization = .notDetermined
    @Published private(set) var deniedPermissions: Set<MissionPermission> = []
    /// Non-nil when an alarm is ringing or its mission is in progress.
    @Published var session: RingingSession?
    /// Set when something the user should know about happened (PRD UX-6).
    @Published var banner: String?

    private let store: AlarmStore
    private let scheduler: any SystemAlarmScheduling
    private let permissions: PermissionManager
    /// Read afresh on every use: a calendar captured at launch keeps the old time
    /// zone after the phone travels, and would schedule 07:00 in the wrong place.
    private let calendar: () -> Calendar
    private var eventTask: Task<Void, Never>?
    private var timeZoneObserver: NSObjectProtocol?
    private var completingMission = false
    /// Reconciliation passes run one at a time. Interleaved passes could each
    /// record a different set of scheduled keys, and a key that is no longer
    /// recorded can never be cancelled — a deleted alarm would keep ringing.
    private var reconcileQueue: Task<Void, Never>?

    private var builder: AlarmRequestBuilder { AlarmRequestBuilder(calendar: calendar()) }

    /// Conservative cap on simultaneously-pending system alarms. AlarmKit does
    /// not document a limit, so the app stays well inside any plausible one and
    /// prioritises rather than assuming (PRD REL-3, open question Q2).
    private let schedulingCapacity = 48

    init(
        store: AlarmStore = AlarmStore(),
        scheduler: (any SystemAlarmScheduling)? = nil,
        permissions: PermissionManager = PermissionManager(),
        calendar: @escaping () -> Calendar = { Calendar.autoupdatingCurrent }
    ) {
        self.store = store
        self.scheduler = scheduler ?? AlarmKitScheduler()
        self.calendar = calendar
        self.permissions = permissions
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        authorization = await scheduler.authorizationStatus()
        deniedPermissions = await permissions.deniedPermissions()
        observeTimeZoneChanges()
        await reload()
        await reconcile()
        observeSystemEvents()
    }

    /// Called whenever the app comes to the foreground.
    func appBecameActive() async {
        // The process may have been suspended across a time-zone change.
        NSTimeZone.resetSystemTimeZone()
        await noteAppLifecycle(.appForegrounded)
        await reconcile()
    }

    func requestAlarmAuthorization() async {
        authorization = await scheduler.requestAuthorization()
        if authorization == .authorized {
            await reconcile()
        }
    }

    /// Asks for alarm permission in context — the first time someone saves an
    /// alarm that should ring — rather than leaving the alarm silently
    /// unscheduled until they find the Reliability Check (PRD PRM-3).
    private func ensureAlarmAuthorization(for alarm: Alarm) async {
        guard alarm.isEnabled else { return }
        authorization = await scheduler.authorizationStatus()
        if authorization == .notDetermined {
            authorization = await scheduler.requestAuthorization()
        }
        if authorization == .denied {
            banner = "Alarms are turned off for Wake Up Kid, so this alarm can't ring. Turn them on in Settings."
        }
    }

    /// PRD TIM-3: wall-clock alarms keep their local time in the new zone, with
    /// one calm notice.
    private func observeTimeZoneChanges() {
        guard timeZoneObserver == nil else { return }
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.timeZoneDidChange() }
        }
    }

    private func timeZoneDidChange() async {
        NSTimeZone.resetSystemTimeZone()
        await reconcile()
        if alarms.contains(where: { $0.isEnabled && $0.scheduleMode == .wallClock }) {
            let zone = TimeZone.current
            let name = zone.localizedName(for: .generic, locale: .current) ?? zone.identifier
            banner = "Time zone changed to \(name). Your alarms will ring at their set times here."
        }
    }

    private func reload() async {
        alarms = await store.allAlarms()
        occurrences = await store.allOccurrences()
    }

    private func observeSystemEvents() {
        eventTask?.cancel()
        let stream = scheduler.events()
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                switch event {
                case .alerting(let id):
                    await self.handleAlerting(systemID: id)
                case .ended:
                    break
                }
            }
        }
    }

    // MARK: - Alarm CRUD

    func save(_ alarm: Alarm) async {
        await store.upsert(alarm)
        await reload()
        await ensureAlarmAuthorization(for: alarm)
        await reconcile()
    }

    func delete(_ alarm: Alarm) async {
        do {
            try await store.setWakeChecks(await store.allWakeChecks().filter { $0.alarm.id != alarm.id })
            try await store.setSnoozes(await store.allSnoozes().filter { $0.alarm.id != alarm.id })
        } catch {
            banner = "Couldn't delete this alarm safely: \(error.localizedDescription)"
            return
        }
        await store.delete(id: alarm.id)
        await reload()
        await reconcile()
    }

    func setEnabled(_ isEnabled: Bool, for alarm: Alarm) async {
        var updated = alarm
        updated.isEnabled = isEnabled
        await save(updated)
    }

    func clearHistory() async {
        await store.deleteAllHistory()
        await reload()
    }

    // MARK: - Reconciliation

    /// Rebuilds the entire set of system alarms from the stored alarms.
    ///
    /// Run at launch, on every return to the foreground, after every edit, after
    /// every firing and after a Lock Screen Stop. Because every system alarm's
    /// identifier is derived deterministically from its occurrence key,
    /// re-running this is idempotent: it can never produce a duplicate alarm, no
    /// matter how many reboots, time-zone changes or sync merges preceded it
    /// (PRD TIM-5, REL-6). Passes are serialised; see `reconcileQueue`.
    func reconcile(now: Date? = nil) async {
        let previous = reconcileQueue
        let pass = Task { @MainActor [weak self] in
            await previous?.value
            await self?.performReconcile(now: now ?? Date())
        }
        reconcileQueue = pass
        await pass.value
    }

    private func performReconcile(now: Date) async {
        // An intent can launch the app in the background without `bootstrap`,
        // and permission can change in Settings while the app is suspended:
        // never plan from a stale view of either.
        authorization = await scheduler.authorizationStatus()
        await reload()
        guard authorization == .authorized else { return }

        let builder = self.builder
        await retireFinishedOneTimeAlarms(now: now, calendar: builder.calendar)

        let pendingChecks = await store.allWakeChecks()
        let allSnoozes = await store.allSnoozes()
        let pendingSnoozes = allSnoozes.filter { pending in
            pending.parentKey == session?.rootKey
                || builder.snoozeRequests(for: pending.alarm, parentKey: pending.parentKey,
                                          round: pending.round, firingAt: pending.fireDate)
                    .contains { $0.fireDate > now }
        }
        if pendingSnoozes.count != allSnoozes.count {
            do {
                try await store.setSnoozes(pendingSnoozes)
            } catch {
                banner = "Couldn't update pending snoozes: \(error.localizedDescription)"
                AlarmyLog.persistence.error("Snooze cleanup failed: \(error.localizedDescription)")
                return
            }
        }
        let dynamic = pendingChecks.flatMap { builder.requests(for: $0) }
            + pendingSnoozes.flatMap {
                builder.snoozeRequests(for: $0.alarm, parentKey: $0.parentKey, round: $0.round, firingAt: $0.fireDate)
            }
        let previousKeys = await store.scheduledOccurrenceKeys()

        // An alarm ringing right now (say the app was opened from its icon rather
        // than from the alert) gets its mission on screen, not a cancellation.
        let alerting = await scheduler.alertingIdentifiers()
        let ringingKeys = previousKeys.filter {
            alerting.contains(SystemAlarmRequest.identifier(for: $0))
                || alerting.contains(SystemAlarmRequest.legacyIdentifier(for: $0))
        }
        for key in ringingKeys.sorted() where session == nil {
            if await store.occurrence(key: key)?.outcome == nil {
                await beginSession(occurrenceKey: key)
            }
        }

        let unfinishedGuards = alarms.flatMap { alarm in
            builder.requests(for: alarm, from: now.addingTimeInterval(-TimeInterval(max(60, alarm.missionGuard.windowMinutes) * 60)))
                .filter { $0.fireDate > now && previousKeys.contains($0.occurrenceKey) }
        }
        let wishlistByKey = Dictionary(
            (alarms.flatMap { builder.requests(for: $0, from: now) } + unfinishedGuards)
                .map { ($0.occurrenceKey, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let wishlist = Array(wishlistByKey.values)
        let affordable = builder.withinBudget(
            wishlist, now: now, capacity: max(0, schedulingCapacity - dynamic.filter { $0.fireDate > now }.count)
        )

        // Preserve any live guard chain: it belongs to a firing already in
        // flight and is not represented in the wish-list.
        var liveChainKeys: Set<String> = []
        if let session {
            liveChainKeys = Set(await store.keysInChain(parentKey: session.rootKey))
        }

        let desiredKeys = Set((affordable + dynamic).map(\.occurrenceKey))
            .union(liveChainKeys)
            .union(ringingKeys)

        let staleIDs = previousKeys.subtracting(desiredKeys).flatMap {
            [SystemAlarmRequest.identifier(for: $0), SystemAlarmRequest.legacyIdentifier(for: $0)]
        }
        var failure: Error?
        do {
            try await scheduler.schedule(affordable + dynamic)
        } catch {
            failure = error
        }
        // Alarms that were deleted, switched off or moved must go even when some
        // other alarm failed to schedule; otherwise they would still ring.
        await scheduler.cancel(ids: staleIDs)
        if let failure {
            // A batch can partially succeed. Track every possible identifier
            // so deletion and the next reconciliation can still cancel it.
            await store.setScheduledKeys(desiredKeys.union(previousKeys))
            banner = (failure as? LocalizedError)?.errorDescription ?? "Some alarms couldn't be scheduled."
            AlarmyLog.scheduling.error("Reconcile failed: \(failure.localizedDescription)")
        } else {
            // Replace old timers before removing them: a failed migration must
            // leave the previous system alarm available.
            await scheduler.cancel(ids: Array(Set(previousKeys.map(SystemAlarmRequest.legacyIdentifier(for:)))))
            await store.setScheduledKeys(desiredKeys)
            if wishlist.count > affordable.count {
                AlarmyLog.scheduling.notice(
                    "Scheduling budget trimmed \(wishlist.count - affordable.count) alarms"
                )
            }
        }
        if session == nil, let due = pendingChecks.first(where: { $0.checkAt <= now }) {
            await beginSession(occurrenceKey: now < due.deadline ? due.checkKey : due.reAlarmKey)
        }
    }

    /// A one-time alarm rings once — the editor promises "ring once, then turn
    /// itself off". When its firing and Mission Guard window are over, switch it
    /// off even if it was only stopped and never completed, so the toggle tells
    /// the truth and nothing can re-arm it for the following day.
    private func retireFinishedOneTimeAlarms(now: Date, calendar: Calendar) async {
        let calculator = AlarmScheduleCalculator(calendar: calendar)
        var retired = false
        for alarm in alarms where alarm.isEnabled && !alarm.isRepeating
            && alarm.scheduleMode == .wallClock && session?.alarm.id != alarm.id {
            guard let firing = calculator.nextFireDate(for: alarm, after: alarm.updatedAt) else { continue }
            let window = TimeInterval(alarm.isGuarded ? alarm.missionGuard.windowMinutes : 0) * 60
            guard now > firing.addingTimeInterval(window + 60) else { continue }
            var finished = alarm
            finished.isEnabled = false
            await store.upsert(finished)
            retired = true
        }
        if retired { await reload() }
    }

    // MARK: - Firing

    private func handleAlerting(systemID: UUID) async {
        let keys = await store.scheduledOccurrenceKeys()
        guard let key = keys.first(where: {
            SystemAlarmRequest.identifier(for: $0) == systemID
                || SystemAlarmRequest.legacyIdentifier(for: $0) == systemID
        }) else {
            return
        }
        await beginSession(occurrenceKey: key)
    }

    /// Called by `StartMissionIntent` when the user taps the secondary button.
    func handleStartMission(occurrenceKey: String) async {
        await beginSession(occurrenceKey: occurrenceKey)
        guard var current = session, current.occurrenceKey == occurrenceKey else { return }
        let transition = AlarmStateMachine.reduce(
            state: current.state, event: .startMission, context: current.context
        )
        current.state = transition.state
        session = current
        await apply(transition.effects, for: current)
    }

    /// Called by `StopAlarmIntent`. This is the moment the product's core
    /// promise is kept: the tone stops, the outcome is recorded honestly as
    /// `dismissedUnverified`, and the Mission Guard chain stays armed.
    func handleStopPressed(occurrenceKey: String) async {
        await recordStop(occurrenceKey: occurrenceKey)
        // The Lock Screen Stop may be the only time the app runs today: top up
        // repeating alarms and re-plan for the current time zone while it can.
        await reconcile()
    }

    private func recordStop(occurrenceKey: String) async {
        await beginSession(occurrenceKey: occurrenceKey)
        guard var current = session, current.occurrenceKey == occurrenceKey else { return }
        if occurrenceKey.contains("#wake-") {
            await stopSystemAudio(for: current)
            current.state = .dismissedUnverified
            await store.updateOccurrence(key: occurrenceKey) {
                $0.outcome = .dismissedUnverified
                $0.resolvedAt = Date()
            }
            session = nil
            await reload()
            return
        }
        if current.mission.type == .none {
            await completeMission()
            return
        }

        let transition = AlarmStateMachine.reduce(
            state: current.state, event: .stopPressed, context: current.context
        )
        current.state = transition.state
        session = current
        await apply(transition.effects, for: current)

        if transition.state.isTerminal { session = nil }
        await reload()
    }

    func completeMission() async {
        guard !completingMission, var current = session else { return }
        completingMission = true
        defer { completingMission = false }
        current.missionSatisfied = true
        session = current

        let transition = AlarmStateMachine.reduce(
            state: current.state, event: .missionCompleted, context: current.context
        )
        if transition.state == .snoozed { current.snoozeCount += 1 }
        if transition.state == .completed {
            do {
                if current.occurrenceKey.contains("#wake-") {
                    if current.occurrenceKey.hasSuffix("#wake-check"),
                       let check = await store.allWakeChecks().first(where: { $0.parentKey == current.rootKey }),
                       Date() >= check.deadline {
                        await beginSession(occurrenceKey: check.reAlarmKey)
                        return
                    }
                    try await store.setWakeChecks(await store.allWakeChecks().filter { $0.parentKey != current.rootKey })
                } else if current.alarm.wakeCheck?.isEnabled == true {
                    let check = PendingWakeCheck(parentKey: current.rootKey, alarm: current.alarm, completedAt: Date())
                    let requests = builder.requests(for: check)
                    do {
                        try await scheduler.schedule(requests)
                        var checks = await store.allWakeChecks().filter { $0.parentKey != current.rootKey }
                        checks.append(check)
                        try await store.setWakeChecks(checks)
                    } catch {
                        await scheduler.cancel(ids: requests.map(\.id))
                        throw error
                    }
                }
                try await store.setSnoozes(await store.allSnoozes().filter { $0.parentKey != current.rootKey })
                if !current.alarm.isRepeating, !current.occurrenceKey.contains("#wake-") {
                    var disabled = current.alarm
                    disabled.isEnabled = false
                    await store.upsert(disabled)
                }
            } catch {
                banner = "Couldn't finish safely: \(error.localizedDescription). Please try again."
                return
            }
        }
        guard await apply(transition.effects, for: current) else { return }

        if session?.id == current.id { session = nil }
        await reload()
        await reconcile()
    }

    func failMission(reason: MissionFailure) async {
        guard var current = session else { return }
        let transition = AlarmStateMachine.reduce(
            state: current.state,
            event: .missionFailed(reason: String(describing: reason)),
            context: current.context
        )
        current.state = transition.state
        current.lastMessage = reason.userMessage
        session = current
        await apply(transition.effects, for: current)
    }

    func noteFallback(from original: MissionType, to replacement: MissionType) async {
        guard var current = session else { return }
        current.lastMessage = "Switched from \(original.displayName) to \(replacement.displayName)."
        session = current
        await store.updateOccurrence(key: current.occurrenceKey) {
            $0.substitutedFrom = original
            $0.failureReasons.append("Fallback: \(original.rawValue) to \(replacement.rawValue)")
        }
    }

    func requestSnooze() async {
        guard var current = session else { return }
        guard !current.occurrenceKey.contains("#wd"), !current.occurrenceKey.contains("#wake-") else {
            banner = "Snooze isn't available for a follow-up alarm."
            return
        }
        if current.alarm.snooze.costsMission && !current.missionSatisfied,
           SnoozePolicy.canSnooze(settings: current.alarm.snooze, snoozeCount: current.snoozeCount, missionSatisfied: true) {
            current.snoozeAfterMission = true
            current.state = .missionActive
            current.lastMessage = "Finish this mission to earn your snooze."
            session = current
            return
        }
        let transition = AlarmStateMachine.reduce(
            state: current.state, event: .snoozeRequested, context: current.context
        )

        if transition.state == .snoozed {
            current.snoozeCount += 1
        }
        guard await apply(transition.effects, for: current) else { return }
        current.state = transition.state
        session = current

        if transition.state == .snoozed {
            session = nil
            await reload()
        }
    }

    func noteAppLifecycle(_ event: AlarmEvent) async {
        guard var current = session else { return }
        let transition = AlarmStateMachine.reduce(
            state: current.state, event: event, context: current.context
        )
        current.state = transition.state
        session = current
        await apply(transition.effects, for: current)
    }

    // MARK: - Session construction

    private func beginSession(occurrenceKey: String) async {
        if session?.occurrenceKey == occurrenceKey { return }
        if await store.occurrence(key: occurrenceKey)?.outcome == .completed { return }

        let rootKey = AlarmStore.rootKey(of: occurrenceKey)
        if let current = session, current.rootKey == rootKey, current.state.isActive,
           occurrenceKey.contains("#wd") {
            await scheduler.stopRinging(id: SystemAlarmRequest.identifier(for: occurrenceKey))
            await scheduler.stopRinging(id: SystemAlarmRequest.legacyIdentifier(for: occurrenceKey))
            return
        }
        let check = await store.allWakeChecks().first { $0.parentKey == rootKey }
        let snooze = await store.allSnoozes().first { $0.parentKey == rootKey }
        var alarm = check?.alarm ?? snooze?.alarm ?? alarms.first(where: { rootKey.hasPrefix($0.id.uuidString) })
        if alarm == nil {
            alarm = await store.allAlarms().first(where: { rootKey.hasPrefix($0.id.uuidString) })
        }
        guard let alarm else {
            AlarmyLog.firing.error("Fired with no matching alarm: \(occurrenceKey, privacy: .public)")
            return
        }

        // Escalate if this is a watchdog, and substitute the mission if a
        // permission it needs has since been revoked (PRD PRM-5).
        var mission = alarm.mission.normalized()
        if occurrenceKey.hasSuffix("#wake-check") { mission = MissionConfig(type: .none) }
        if occurrenceKey.contains("#wd"), alarm.missionGuard.escalates {
            mission = mission.escalated()
        }

        var substitutedFrom: MissionType?
        deniedPermissions = await permissions.deniedPermissions()
        if mission.type != .combination && !mission.requiredPermissions.isDisjoint(with: deniedPermissions) {
            substitutedFrom = mission.type
            let fallback = alarm.resolvedFallback(excluding: deniedPermissions)
            mission = MissionConfig(type: fallback, difficulty: mission.difficulty)
            banner = "\(substitutedFrom!.displayName) needs a permission you've turned off, so we switched to \(fallback.displayName)."
        }

        let scheduledAt = Date()
        let previous = await store.occurrence(key: occurrenceKey)
        let count = max(SnoozePolicy.count(in: occurrenceKey), previous?.snoozeCount ?? 0)
        let occurrence = previous ?? AlarmOccurrence(
            alarmID: alarm.id,
            occurrenceKey: occurrenceKey,
            scheduledAt: scheduledAt,
            firedAt: scheduledAt,
            missionType: mission.type,
            difficulty: mission.difficulty,
            snoozeCount: count,
            substitutedFrom: substitutedFrom
        )
        // Written before the UI updates, so a crash cannot lose the record.
        await store.record(occurrence)

        session = RingingSession(
            id: SystemAlarmRequest.identifier(for: occurrenceKey),
            occurrenceKey: occurrenceKey,
            alarm: alarm,
            mission: mission,
            state: .ringing,
            snoozeCount: count,
            missionSatisfied: false,
            startedAt: previous?.firedAt ?? scheduledAt,
            substitutedFrom: substitutedFrom
        )
        await reload()
    }

    // MARK: - Effects

    @discardableResult
    private func apply(_ effects: [AlarmEffect], for session: RingingSession) async -> Bool {
        for effect in effects {
            switch effect {

            case .cancelWatchdogChain:
                // Only ever reached from `.missionCompleted`.
                let keys = await store.keysInChain(parentKey: session.rootKey)
                    .filter { !$0.contains("#wake-") || session.occurrenceKey.contains("#wake-") }
                await scheduler.cancel(ids: keys.flatMap {
                    [SystemAlarmRequest.identifier(for: $0), SystemAlarmRequest.legacyIdentifier(for: $0)]
                })
                var remaining = await store.scheduledOccurrenceKeys()
                remaining.subtract(keys)
                await store.setScheduledKeys(remaining)
                AlarmyLog.firing.notice("Mission completed — guard chain cancelled")

            case .preserveWatchdogChain:
                // Deliberately nothing. The chain is what brings the alarm back.
                AlarmyLog.firing.notice("Alarm silenced without a mission — guard chain left armed")

            case .rescheduleWatchdogChain:
                break // Handled as part of `.scheduleSnooze`.

            case .scheduleSnooze(let minutes):
                guard await scheduleSnooze(minutes: minutes, for: session) else { return false }

            case .recordOutcome(let outcome):
                let elapsed = Int(Date().timeIntervalSince(session.startedAt) * 1000)
                await store.updateOccurrence(key: session.occurrenceKey) { occurrence in
                    occurrence.outcome = outcome
                    occurrence.resolvedAt = Date()
                    occurrence.snoozeCount = session.snoozeCount
                    if outcome == .completed { occurrence.timeToCompleteMS = elapsed }
                }

            case .recordFailedAttempt(let reason):
                await store.updateOccurrence(key: session.occurrenceKey) { occurrence in
                    occurrence.attempts += 1
                    occurrence.failureReasons.append(reason)
                }

            case .stopAudio:
                await stopSystemAudio(for: session)

            case .markAudioSuppressed(let reason):
                await store.updateOccurrence(key: session.occurrenceKey) { occurrence in
                    occurrence.audioSuppression = reason
                }
                if let explanation = reason.userExplanation { banner = explanation }

            case .notify(let message):
                banner = message

            case .startAudio, .rePresentAlarm, .regenerateChallenge,
                 .preserveMissionProgress, .rerouteAudioToSpeaker:
                // Handled by the mission runner and the audio session, which own
                // that state directly.
                break
            }
        }
        return true
    }

    private func scheduleSnooze(minutes: Int, for session: RingingSession) async -> Bool {
        let round = SnoozePolicy.count(in: session.occurrenceKey) + 1
        let fireDate = Date().addingTimeInterval(TimeInterval(minutes * 60))
        let requests = builder.snoozeRequests(
            for: session.alarm,
            parentKey: session.rootKey,
            round: round,
            firingAt: fireDate
        )

        do {
            try await scheduler.schedule(requests)
            var pending = await store.allSnoozes().filter { $0.parentKey != session.rootKey }
            pending.append(PendingSnooze(alarm: session.alarm, parentKey: session.rootKey, round: round, fireDate: fireDate))
            try await store.setSnoozes(pending)
            let oldKeys = await store.keysInChain(parentKey: session.rootKey)
                .filter { !requests.map(\.occurrenceKey).contains($0) }
            await scheduler.cancel(ids: oldKeys.flatMap {
                [SystemAlarmRequest.identifier(for: $0), SystemAlarmRequest.legacyIdentifier(for: $0)]
            })
            var keys = await store.scheduledOccurrenceKeys()
            keys.subtract(oldKeys)
            keys.formUnion(requests.map(\.occurrenceKey))
            await store.setScheduledKeys(keys)
            banner = "Snoozed for \(minutes) minutes."
            return true
        } catch {
            await scheduler.cancel(ids: requests.map(\.id))
            banner = "Snooze failed. Your alarm is still active; try again or finish the mission."
            AlarmyLog.scheduling.error("Snooze scheduling failed: \(error.localizedDescription)")
            return false
        }
    }

    private func stopSystemAudio(for session: RingingSession) async {
        await scheduler.stopRinging(id: session.id)
        await scheduler.stopRinging(id: SystemAlarmRequest.legacyIdentifier(for: session.occurrenceKey))
    }

    // MARK: - Derived state

    var statistics: WakeStatistics {
        StatisticsCalculator.summarise(occurrences)
    }

    /// Everything currently standing between the user and a reliable alarm
    /// (PRD REL-9, the Reliability Check screen).
    var reliabilityIssues: [ReliabilityIssue] {
        var issues: [ReliabilityIssue] = []

        switch authorization {
        case .notDetermined:
            issues.append(.alarmPermissionMissing)
        case .denied:
            issues.append(.alarmPermissionDenied)
        case .unavailable:
            issues.append(.platformTooOld)
        case .authorized:
            break
        }

        let needed = Set(alarms.filter(\.isEnabled).flatMap { $0.mission.requiredPermissions })
        for permission in needed.intersection(deniedPermissions).sorted(by: { $0.rawValue < $1.rawValue }) {
            issues.append(.missionPermissionDenied(permission))
        }

        if alarms.contains(where: { $0.isEnabled && !$0.isGuarded && $0.mission.type != .none }) {
            issues.append(.missionGuardOff)
        }

        return issues
    }
}

enum ReliabilityIssue: Hashable, Identifiable {
    case alarmPermissionMissing
    case alarmPermissionDenied
    case platformTooOld
    case missionPermissionDenied(MissionPermission)
    case missionGuardOff

    var id: String { String(describing: self) }

    var title: String {
        switch self {
        case .alarmPermissionMissing: return "Alarm permission not granted yet"
        case .alarmPermissionDenied: return "Alarm permission is turned off"
        case .platformTooOld: return "This iOS version can't run reliable alarms"
        case .missionPermissionDenied(let permission): return "\(permission.displayName) access is off"
        case .missionGuardOff: return "Mission Guard is off for some alarms"
        }
    }

    /// Plain language, no blame, and always a next step (PRD UX-6).
    var detail: String {
        switch self {
        case .alarmPermissionMissing:
            return "Wake Up Kid needs permission to schedule alarms that break through Silent Mode and Focus."
        case .alarmPermissionDenied:
            return "Without this, your alarms will not sound when your phone is silenced. Turn it back on in Settings."
        case .platformTooOld:
            return "Reliable alarms need iOS 26 or later. Alarms will still work, but they will respect the mute switch."
        case .missionPermissionDenied(let permission):
            return "Alarms using this mission will switch to a backup mission. \(permission.rationale)"
        case .missionGuardOff:
            return "Pressing Stop on these alarms will silence them for good, even if you never got up."
        }
    }

    var isBlocking: Bool {
        switch self {
        case .alarmPermissionMissing, .alarmPermissionDenied, .platformTooOld: return true
        case .missionPermissionDenied, .missionGuardOff: return false
        }
    }
}
