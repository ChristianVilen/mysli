import Cocoa

/// The AI step of onboarding: the same choices as the AI page of Settings, which save at once, and the
/// state of the speech models, which download in the background. The step shows exactly when Meetings or
/// Dictation is chosen.
@MainActor
final class OnboardingAIStep: NSStackView {
    let ai: AISettingsView
    let speechModels: SpeechModelRow

    var controls: [NSView] { ai.controls + speechModels.controls }

    init(settings: Settings, apiKeys: APIKeys, shellPaths: ShellToolPaths, speechModels: any SpeechModelDownloading,
         openURL: @escaping (URL) -> Void) {
        ai = AISettingsView(settings: settings, apiKeys: apiKeys, shellPaths: shellPaths, place: .setup, openURL: openURL)
        self.speechModels = SpeechModelRow(models: speechModels, place: .setup)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 16
        for view in [
            SettingsLayout.page(title: "Choose your AI tools", subtitle: "Meetings get a summary, and dictated words get polish, from the tools you choose here. You can change this later in Settings."),
            ai,
            self.speechModels
        ] {
            SettingsLayout.add(view, to: self)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
