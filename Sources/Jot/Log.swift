import OSLog

/// jot's log, local to this Mac (`log show --predicate 'subsystem == "com.lockyc.jot"'`): every
/// failure, and each command run by id. Never a note's text.
enum Log {
    static let app = Logger(subsystem: "com.lockyc.jot", category: "app")
}
