import Cocoa

/// The Meetings step of onboarding. Each control saves at once, through the same path as its
/// control on the Meetings page of Settings. `refresh()` only reads the saved values.
@MainActor
final class OnboardingMeetingsStep: NSStackView {
    let chooseFolder = NSButton(title: "Choose…", target: nil, action: nil)
    let language: MeetingLanguagePopUp
    let languageNote = SettingsLayout.label("", size: 11, secondary: true)
    let reminders = NSSwitch()
    let reminderTime = CalendarReminderTimePopUp()
    private let folderPath = NSTextField(labelWithString: "")
    private let settings: Settings
    private let actions: OnboardingActions

    var controls: [NSView] { [chooseFolder, language, reminders] + [reminderTime].filter(\.isEnabled) }

    init(settings: Settings, languages: any MeetingLanguageListing, actions: OnboardingActions) {
        self.settings = settings
        self.actions = actions
        language = MeetingLanguagePopUp(settings: settings, languages: languages)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 16
        chooseFolder.target = self
        chooseFolder.action = #selector(chooseFolderClicked)
        chooseFolder.setAccessibilityLabel("Choose meetings folder")
        reminders.target = self
        reminders.action = #selector(remindersClicked)
        reminders.setAccessibilityLabel("Calendar reminders")
        reminderTime.onChoose = { [actions] in actions.setReminderTime($0) }
        language.onChoose = actions.meetingLanguageChanged
        languageNote.isHidden = true
        language.onNoteChanged = { [weak self] note in
            self?.languageNote.stringValue = note ?? ""
            self?.languageNote.isHidden = note == nil
        }
        folderPath.setAccessibilityLabel("Meetings folder")
        let meetingsAlone = RequiredPermissions(tools: [.meetings], calendarReminders: false).permissions
        let remindersNeed = RequiredPermissions(tools: [.meetings], calendarReminders: true).permissions
            .filter { !meetingsAlone.contains($0) }.map(\.title).joined(separator: ", ")
        let languageColumn = SettingsLayout.stack(spacing: 6)
        SettingsLayout.add(
            SettingsLayout.row("Language", detail: "The language spoken in your meetings, or Automatic to detect it.", control: language),
            to: languageColumn
        )
        SettingsLayout.add(languageNote, to: languageColumn)
        for view in [
            SettingsLayout.page(title: "Set up Meetings", subtitle: "Choose where meetings go and which language people speak in them. You can change this later in Settings."),
            SettingsLayout.group([
                SettingsLayout.row("Meetings folder", value: folderPath, control: chooseFolder),
                languageColumn,
                SettingsLayout.row("Calendar reminders", detail: "Offers to record when a calendar event starts. Mysli never records by itself. Needs: \(remindersNeed)",
                                   control: reminders),
                SettingsLayout.row("Remind me", control: reminderTime)
            ]),
            SettingsNote("A new folder is for new meetings only. Mysli moves no files.")
        ] {
            SettingsLayout.add(view, to: self)
        }
        setCustomSpacing(6, after: arrangedSubviews[1])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func refresh() {
        folderPath.stringValue = settings.meetingsFolder.path
        folderPath.toolTip = folderPath.stringValue
        folderPath.setAccessibilityValue(folderPath.stringValue)
        language.refresh()
        reminders.state = settings.calendarRecordingRemindersEnabled ? .on : .off
        reminderTime.minutes = settings.calendarReminderLeadMinutes
        reminderTime.isEnabled = settings.calendarRecordingRemindersEnabled
    }

    @objc private func chooseFolderClicked() { actions.chooseFolder() }
    @objc private func remindersClicked() { actions.setReminders(reminders.state == .on) }
}
