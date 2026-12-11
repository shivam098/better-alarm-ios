import Foundation

/// A local clock reading, e.g. 07:00.
public struct LocalTime: Hashable, Sendable {
    public let hour: Int
    public let minute: Int

    public init(hour: Int, minute: Int) {
        self.hour = hour
        self.minute = minute
    }
}

/// Decides when a wall-clock firing can be handed to the system as "07:00 local"
/// instead of as a fixed instant (PRD TIM-1, E18).
///
/// A fixed instant computed in London still rings at London's 07:00 after the
/// phone has flown to New York, and the app may not run in between to fix it.
/// A local-time schedule is re-evaluated by the system after a time-zone change.
/// It always means "the next time the clock reads 07:00", so it is only safe for
/// the firing that is in fact the next one; later firings stay fixed and are
/// re-planned the next time the app runs.
public enum WallClockSchedule {

    /// The local time of `fireDate` if a "next time the clock reads this" schedule,
    /// evaluated at `now`, lands exactly on `fireDate`. Otherwise `nil`, meaning the
    /// caller should schedule the fixed instant.
    ///
    /// Returns `nil` within an hour of a daylight-saving transition, where a
    /// local time may not exist or may occur twice: there the calendar's own
    /// policy (PRD TIM-4) decides, through the fixed instant.
    public static func nextLocalTime(of fireDate: Date, after now: Date, calendar: Calendar) -> LocalTime? {
        guard fireDate > now else { return nil }

        let zone = calendar.timeZone
        guard zone.secondsFromGMT(for: fireDate.addingTimeInterval(-3600))
                == zone.secondsFromGMT(for: fireDate.addingTimeInterval(3600)) else { return nil }

        let parts = calendar.dateComponents([.hour, .minute, .second], from: fireDate)
        guard let hour = parts.hour, let minute = parts.minute, parts.second == 0 else { return nil }

        guard let next = calendar.nextDate(
            after: now,
            matching: DateComponents(hour: hour, minute: minute),
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        ), next == fireDate else { return nil }

        return LocalTime(hour: hour, minute: minute)
    }
}
