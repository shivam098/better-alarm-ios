import XCTest
import AlarmKit
import AlarmyCore
@testable import WakeUpKid

/// How requests are handed to AlarmKit. `AlarmKit` also declares `Alarm`, so the
/// app's model is written `AlarmyCore.Alarm` here.
final class AlarmKitScheduleTests: XCTestCase {

    func testNextWallClockFiringAndItsGuardFollowLocalTimeWhileLaterOnesStayFixed() throws {
        var london = Calendar(identifier: .gregorian)
        london.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let now = try XCTUnwrap(london.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 22)))
        let tomorrow = try XCTUnwrap(london.date(from: DateComponents(year: 2026, month: 6, day: 11, hour: 7)))
        let dayAfter = try XCTUnwrap(london.date(from: DateComponents(year: 2026, month: 6, day: 12, hour: 7)))
        let alarm = AlarmyCore.Alarm(hour: 7, minute: 0, repeatDays: Set(Weekday.allCases))
        let builder = AlarmRequestBuilder(calendar: london)
        let requests = builder.requests(for: alarm, from: now)

        let next = try XCTUnwrap(requests.first { $0.role == .primary && $0.fireDate == tomorrow })
        XCTAssertEqual(AlarmKitScheduler.alarmSchedule(for: next, now: now, calendar: london),
                       .relative(.init(time: .init(hour: 7, minute: 0), repeats: .never)))

        let firstFollowUp = try XCTUnwrap(requests.first { $0.role == .watchdog(index: 1) && $0.fireDate > now })
        XCTAssertEqual(AlarmKitScheduler.alarmSchedule(for: firstFollowUp, now: now, calendar: london),
                       .relative(.init(time: .init(hour: 7, minute: 1), repeats: .never)))

        // "Next 07:00" would ring a day early for the firing after it.
        let later = try XCTUnwrap(requests.first { $0.role == .primary && $0.fireDate == dayAfter })
        XCTAssertEqual(AlarmKitScheduler.alarmSchedule(for: later, now: now, calendar: london), .fixed(dayAfter))

        // A snooze means "nine minutes from now" in any time zone.
        let snooze = try XCTUnwrap(builder.snoozeRequests(
            for: alarm, parentKey: next.occurrenceKey, round: 1, firingAt: tomorrow.addingTimeInterval(9 * 60)
        ).first)
        XCTAssertEqual(AlarmKitScheduler.alarmSchedule(for: snooze, now: tomorrow, calendar: london),
                       .fixed(snooze.fireDate))
    }
}
