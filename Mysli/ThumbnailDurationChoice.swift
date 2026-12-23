import Foundation

struct ThumbnailDurationChoice: Equatable {
    let title: String
    let duration: Double

    static var presets: [Self] {
        [3, 5, 15].map { Self(title: Duration.seconds($0).inWords(), duration: $0) } + [Self(title: "Forever", duration: 0)]
    }

    /// The preset choices, plus a custom entry when `current` is a saved value outside `presets`.
    static func choices(including current: Double) -> [Self] {
        guard !presets.contains(where: { $0.duration == current }) else { return presets }
        return presets + [Self(title: "Custom (\(Duration.seconds(current).inWords()))", duration: current)]
    }
}
