import Foundation

struct MeetingContextFile {
    static let maximumBytes = 16_384
    private let url: () -> URL?

    init(url: @escaping () -> URL?) {
        self.url = url
    }

    func read() -> String? {
        guard let url = url() else { return nil }
        let text: String
        switch RegularTextFile.read(url, maxBytes: Self.maximumBytes) {
        case .loaded(let loaded):
            text = loaded
        case .missing:
            return nil
        case .tooLarge:
            omit(url, reason: "larger than \(Self.maximumBytes / 1024) KiB")
            return nil
        case .unreadable(let reason):
            omit(url, reason: reason)
            return nil
        }
        // agy gets the context in its prompt argument, and Foundation cannot pass a NUL byte there.
        guard !text.utf8.contains(0) else {
            omit(url, reason: "contains a NUL byte")
            return nil
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    private func omit(_ url: URL, reason: String) {
        Log.meeting.error("Meeting context omitted at \(url.path): \(reason, privacy: .public).")
    }
}
