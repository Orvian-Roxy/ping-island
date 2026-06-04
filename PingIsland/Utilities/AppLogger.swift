import Foundation
import os

enum AppLogger {
    static let subsystem = "com.wudanwu.pingisland"

    static func logger(category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }

    /// Log current process memory usage (resident size) for diagnostics.
    static func logMemoryUsage(label: String) {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }
        let mb = Double(info.resident_size) / 1024 / 1024
        let line = "[\(label)] resident: \(String(format: "%.1f", mb)) MB\n"
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/memory_log.txt")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8) ?? Data())
            handle.closeFile()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
