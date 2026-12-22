import Foundation
import Darwin

protocol LogReading: Sendable {
    func rows(in interval: DateInterval?) async throws -> [LogRow]
}

extension LogReading {
    @concurrent
    func filteredRows(using filter: LogFilter, now: Date, launchDate: Date,
                      processID: Int32, calendar: Calendar) async throws -> [LogRow] {
        try Task.checkCancellation()
        let rows = try await rows(in: filter.range.interval(now: now, launchDate: launchDate, calendar: calendar))
        try Task.checkCancellation()
        return filter.rows(rows, now: now, launchDate: launchDate, processID: processID, calendar: calendar)
    }
}

actor LogFileReader: LogReading {
    private let folder: URL
    /// Read at each use, so the file names follow a time-zone change without a relaunch.
    private let timeZone: @Sendable () -> TimeZone
    private let load: @Sendable (URL) throws -> Data
    private var cache: [URL: CachedFile] = [:]

    init(folder: URL, timeZone: @escaping @Sendable () -> TimeZone = { .current },
         load: @escaping @Sendable (URL) throws -> Data = { try LogFileReader.readFile($0) }) {
        self.folder = folder
        self.timeZone = timeZone
        self.load = load
    }

    /// Returns the rows of every file that can hold a row in the interval. `LogFilter` decides which rows stay.
    func rows(in interval: DateInterval?) throws -> [LogRow] {
        try Task.checkCancellation()
        let timeZone = timeZone()
        let files = try LogFileEntry.list(in: folder, timeZone: timeZone)
        let fileDays = interval.map { Self.fileDays(around: $0, in: timeZone) }
        var current: [URL: CachedFile] = [:]
        var result: [LogRow] = []
        for file in files.sorted(by: { $0.url.lastPathComponent < $1.url.lastPathComponent }) {
            try Task.checkCancellation()
            guard Self.date(file.day, isIn: fileDays) else { continue }
            let url = file.url
            let stamp = file.stamp
            let entry: CachedFile
            if let cached = cache[url], cached.stamp == stamp, cached.day == file.day {
                entry = cached
            } else {
                let data: Data
                do { data = try load(url) }
                catch let error as POSIXError where error.code == .ENOENT { continue }
                let text = String(decoding: data, as: UTF8.self)
                var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
                if lines.last == "" { lines.removeLast() }
                entry = CachedFile(stamp: stamp, day: file.day, rows: lines.enumerated().map {
                    LogRow(text: $0.element, day: file.day, id: .file(stamp.identity, line: $0.offset))
                })
            }
            current[url] = entry
            result.append(contentsOf: entry.rows)
        }
        cache = current
        return result
    }

    struct PreviousRun: Sendable {
        let processID: Int32
        let lastLine: Date
        let didQuit: Bool
    }

    /// The process that wrote the newest line before `processID` did. Reads only the end of a file.
    func previousRun(before processID: Int32, quitLine: String) throws -> PreviousRun? {
        let files = try LogFileEntry.list(in: folder, timeZone: timeZone())
        for file in files.sorted(by: { $0.url.lastPathComponent > $1.url.lastPathComponent }) {
            let text = String(decoding: try Self.readFile(file.url, onlyLast: 65_536), as: UTF8.self)
            let lines = text.components(separatedBy: "\n").compactMap(LogLine.init(parsing:))
            guard let last = lines.last(where: { $0.processID != processID }) else { continue }
            // Not only the last line: a background task can write one more line while the app quits.
            let didQuit = lines.contains { $0.processID == last.processID && $0.message == quitLine }
            return PreviousRun(processID: last.processID, lastLine: last.date, didQuit: didQuit)
        }
        return nil
    }

    /// A daily file is named for the day in the time zone that wrote it. Time zones run from UTC-12
    /// to UTC+14, so after a time-zone change a file named up to two days before or after the range
    /// can hold rows from inside the range.
    private static func fileDays(around interval: DateInterval, in timeZone: TimeZone) -> DateInterval {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return DateInterval(start: calendar.date(byAdding: .day, value: -2, to: interval.start)!,
                            end: calendar.date(byAdding: .day, value: 2, to: interval.end)!)
    }

    /// Unlike `DateInterval.contains`, leaves out the end, which is the start of the next day.
    private static func date(_ date: Date, isIn interval: DateInterval?) -> Bool {
        interval.map { date >= $0.start && date < $0.end } ?? true
    }

    private struct CachedFile {
        let stamp: LogFileEntry.Stamp
        /// The rows carry it, and it changes with the time zone.
        let day: Date
        let rows: [LogRow]
    }

    private static func readFile(_ url: URL, onlyLast limit: Int64 = .max) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw systemError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw systemError() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        var remaining = min(info.st_size, limit)
        try handle.seek(toOffset: UInt64(info.st_size - remaining))
        var data = Data()
        while remaining > 0 {
            try Task.checkCancellation()
            guard let part = try handle.read(upToCount: Int(min(remaining, 65_536))), !part.isEmpty else { break }
            data.append(part)
            remaining -= Int64(part.count)
        }
        return data
    }

    private static func systemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
