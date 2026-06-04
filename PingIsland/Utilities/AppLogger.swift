import Foundation
import os

enum AppLogger {
    static let subsystem = "com.wudanwu.pingisland"

    static func logger(category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
}
