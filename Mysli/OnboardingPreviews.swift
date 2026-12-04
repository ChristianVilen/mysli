#if DEBUG
import AppKit
import SwiftUI

#Preview("Onboarding · Full flow", traits: .fixedLayout(width: 760, height: 700)) {
    onboardingPreview(startingAt: .welcome)
}

#Preview("Onboarding · Choose tools", traits: .fixedLayout(width: 760, height: 700)) {
    onboardingPreview(startingAt: .tools)
}

#Preview("Onboarding · Meetings", traits: .fixedLayout(width: 760, height: 700)) {
    onboardingPreview(startingAt: .meetings)
}

#Preview("Onboarding · AI", traits: .fixedLayout(width: 760, height: 700)) {
    onboardingPreview(startingAt: .ai)
}

#Preview("Onboarding · Screenshot shortcuts", traits: .fixedLayout(width: 760, height: 700)) {
    onboardingPreview(startingAt: .screenshots)
}

#Preview("Onboarding · Allow access", traits: .fixedLayout(width: 760, height: 700)) {
    onboardingPreview(startingAt: .permissions)
}

@MainActor
func onboardingPreview(startingAt step: Onboarding.Step) -> NSViewController {
    let defaults = PreviewDefaults()
    let settings = Settings(defaults: defaults.values, loginItem: PreviewLoginItem())
    let model = Onboarding(settings: settings, defaults: defaults.values, screenshotConflicts: { [.captureArea] })
    let tools = SettingsPreviews.tools(for: settings)
    model.onApplyChoices = { tools.apply($0) }

    if step != .welcome { model.advance() }
    if step != .welcome, step != .tools {
        for tool in [MysliTool.screenshots, .meetings, .dictation] { model.setTool(tool, enabled: true) }
        while model.step != step, model.step != .permissions { model.advance() }
    }

    return SettingsPreviews.controller(settings: settings, tools: tools, onboarding: model).makePreview(retaining: defaults)
}
#endif
