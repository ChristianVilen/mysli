import Cocoa

/// Optional onboarding step to connect a local Markdown knowledge base (such as an Obsidian vault)
/// right after configuring Meetings. Reuses `KnowledgeBasesSettingsView` so setup and Settings
/// share one path and write nothing unless the user adds or edits a knowledge base.
@MainActor
final class OnboardingKnowledgeBaseStep: NSStackView {
    let knowledgeBasesView: KnowledgeBasesSettingsView
    var onChange: (() -> Void)?

    var controls: [NSView] { knowledgeBasesView.controls }

    init(settings: Settings,
         apiKeys: APIKeys,
         detector: any KnowledgeBaseSetupDetecting = InertKnowledgeBaseSetupDetector(),
         knownWordsFile: KnownWordsFile? = nil,
         makeStore: @escaping @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore = { KnowledgeBaseStoreFactory.makeStore(for: $0) },
         chooseFolder: @escaping SettingsWindowController.Picker = SettingsWindowController.folderPicker) {
        knowledgeBasesView = KnowledgeBasesSettingsView(
            settings: settings,
            apiKeys: apiKeys,
            detector: detector,
            knownWordsFile: knownWordsFile ?? KnownWordsFile(url: { settings.knownWordsFile }),
            makeStore: makeStore,
            chooseFolder: chooseFolder
        )
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 16
        knowledgeBasesView.onChange = { [weak self] in self?.onChange?() }
        for view in [
            SettingsLayout.page(
                title: "Connect a knowledge base",
                subtitle: "Optional. Connect a local Markdown folder, such as your Obsidian notes, so meeting summaries use your docs and Ask searches both. You can also set this up later on the Knowledge Bases page in Settings."
            ),
            knowledgeBasesView
        ] {
            SettingsLayout.add(view, to: self)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func refresh() {
        knowledgeBasesView.refresh()
    }
}
