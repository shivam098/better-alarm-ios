import Foundation
import os

/// Logging subsystems. Alarm reliability problems are almost always diagnosed
/// after the fact, from a device the developer does not have, so the scheduling
/// and firing paths are logged deliberately and consistently.
///
/// Nothing logged here contains mission content, photos, or anything that could
/// identify the user (PRD PRI-3).
enum AlarmyLog {
    private static let subsystem = "dev.wakeupkid.app"

    static let scheduling = Logger(subsystem: subsystem, category: "scheduling")
    static let firing = Logger(subsystem: subsystem, category: "firing")
    static let mission = Logger(subsystem: subsystem, category: "mission")
    static let persistence = Logger(subsystem: subsystem, category: "persistence")
    static let sensors = Logger(subsystem: subsystem, category: "sensors")
}
