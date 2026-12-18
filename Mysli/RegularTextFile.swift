import Darwin
import Foundation

enum RegularTextFile {
    enum Outcome: Equatable, Sendable {
        case loaded(String)
        case missing
        case tooLarge
        case unreadable(String)
    }

    static func read(_ url: URL, maxBytes: Int) -> Outcome {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            return errno == ENOENT ? .missing : .unreadable("could not open file")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            return .unreadable("could not inspect file")
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return .unreadable("not a regular file")
        }
        var bytes = [UInt8](repeating: 0, count: maxBytes + 1)
        var count = 0
        while count < bytes.count {
            let readCount = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(descriptor, buffer.baseAddress!.advanced(by: count), buffer.count - count)
            }
            if readCount == 0 { break }
            if readCount < 0 {
                if errno == EINTR { continue }
                return .unreadable("could not read file")
            }
            count += readCount
        }
        guard count <= maxBytes else { return .tooLarge }
        guard let text = String(validating: bytes.prefix(count), as: UTF8.self) else {
            return .unreadable("not UTF-8 text")
        }
        return .loaded(text)
    }
}
