import Foundation

struct SemanticVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init(_ major: Int, _ minor: Int, _ patch: Int = 0) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
    }

    /// Parses strings like `"1.4.0"`, `"1.4.0-local"`, `"V1.5.2"`, or `"1.4"`.
    init?(_ raw: String) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        if let separator = cleaned.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            cleaned = String(cleaned[..<separator])
        }
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count, numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        self.major = numbers[0]
        self.minor = numbers[1]
        self.patch = numbers.count == 3 ? numbers[2] : 0
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

enum FeatureSpotlightID: String, Codable, CaseIterable, Hashable, Sendable {
    case teamsSpeakerNames = "teams-speaker-names"
    case knowledgeBases = "knowledge-bases"
    case appleOnDeviceSummaries = "apple-on-device-summaries"
    case askAcrossMeetings = "ask-across-meetings"
}

enum FeatureSpotlightAction: Equatable {
    case enableTeamsSpeakerNames
    case openSettingsPage(SettingsPage)
    case openWorkspaceAsk
}

struct FeatureSpotlightContext: Equatable {
    var onboardingFinished: Bool
    var onboardingFinishedVersion: SemanticVersion?
    var meetingsEnabled: Bool
    var teamsSpeakerNamesEnabled: Bool
    var accessibilityGranted: Bool
    var hasKnowledgeBases: Bool
    var onDeviceSummaryAvailable: Bool
    var summaryTool: SummaryTool

    init(onboardingFinished: Bool = true,
         onboardingFinishedVersion: SemanticVersion? = nil,
         meetingsEnabled: Bool = true,
         teamsSpeakerNamesEnabled: Bool = false,
         accessibilityGranted: Bool = false,
         hasKnowledgeBases: Bool = false,
         onDeviceSummaryAvailable: Bool = false,
         summaryTool: SummaryTool = .automatic) {
        self.onboardingFinished = onboardingFinished
        self.onboardingFinishedVersion = onboardingFinishedVersion
        self.meetingsEnabled = meetingsEnabled
        self.teamsSpeakerNamesEnabled = teamsSpeakerNamesEnabled
        self.accessibilityGranted = accessibilityGranted
        self.hasKnowledgeBases = hasKnowledgeBases
        self.onDeviceSummaryAvailable = onDeviceSummaryAvailable
        self.summaryTool = summaryTool
    }
}

struct FeatureSpotlight {
    let id: FeatureSpotlightID
    let introducedVersion: SemanticVersion
    let priority: Int
    let makeTitle: (String) -> String
    let makeBody: (String) -> String
    let primaryButtonTitle: String
    let action: FeatureSpotlightAction
    let isEligible: (FeatureSpotlightContext) -> Bool

    func title(appName: String = Bundle.main.appName) -> String { makeTitle(appName) }
    func body(appName: String = Bundle.main.appName) -> String { makeBody(appName) }

    static func spotlight(for id: FeatureSpotlightID) -> FeatureSpotlight? {
        all.first { $0.id == id }
    }

    static let all: [FeatureSpotlight] = [
        FeatureSpotlight(
            id: .teamsSpeakerNames,
            introducedVersion: SemanticVersion(1, 4, 0),
            priority: 400,
            makeTitle: { _ in "See who’s speaking in Teams" },
            makeBody: { appName in
                "\(appName) can read Microsoft Teams speaker badges using the \(MysliPermission.accessibility.title) permission so your transcripts show who said what."
            },
            primaryButtonTitle: "Enable",
            action: .enableTeamsSpeakerNames,
            isEligible: { context in
                context.meetingsEnabled && !(context.teamsSpeakerNamesEnabled && context.accessibilityGranted)
            }
        ),
        FeatureSpotlight(
            id: .knowledgeBases,
            introducedVersion: SemanticVersion(1, 4, 0),
            priority: 300,
            makeTitle: { _ in "Ground summaries in your docs" },
            makeBody: { appName in
                "Connect a local Markdown folder so \(appName) pulls relevant context into meeting summaries, Ask, and your glossary."
            },
            primaryButtonTitle: "Set up",
            action: .openSettingsPage(.knowledgeBases),
            isEligible: { context in
                context.meetingsEnabled && !context.hasKnowledgeBases
            }
        ),
        FeatureSpotlight(
            id: .appleOnDeviceSummaries,
            introducedVersion: SemanticVersion(1, 4, 0),
            priority: 200,
            makeTitle: { _ in "Private summaries on this Mac" },
            makeBody: { _ in
                "Summarize meetings with Apple Intelligence completely on device—no API key, CLI, or cloud upload needed."
            },
            primaryButtonTitle: "Review in AI",
            action: .openSettingsPage(.ai),
            isEligible: { context in
                context.meetingsEnabled && context.onDeviceSummaryAvailable && context.summaryTool != .appleOnDevice
            }
        ),
        FeatureSpotlight(
            id: .askAcrossMeetings,
            introducedVersion: SemanticVersion(1, 4, 0),
            priority: 100,
            makeTitle: { _ in "Ask across past meetings" },
            makeBody: { _ in
                "Get quick answers synthesized across your recent summaries—and any Ask-enabled knowledge base—right from the Ask tab."
            },
            primaryButtonTitle: "Try Ask",
            action: .openWorkspaceAsk,
            isEligible: { context in
                context.meetingsEnabled && context.summaryTool != .appleOnDevice
            }
        )
    ]
}
