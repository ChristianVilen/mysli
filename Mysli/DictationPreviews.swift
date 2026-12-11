#if DEBUG
import AppKit
import SwiftUI

private struct DictationPreviewCanvas: View {
    let state: DictationPresentation
    let dark: Bool

    var body: some View {
        ZStack {
            LinearGradient(
                colors: dark
                    ? [Color(red: 0.11, green: 0.12, blue: 0.16), Color(red: 0.08, green: 0.09, blue: 0.12)]
                    : [Color(red: 0.92, green: 0.94, blue: 0.98), Color(red: 0.85, green: 0.89, blue: 0.95)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            DictationPanelPreviewHost(state: state)
        }
        .preferredColorScheme(dark ? .dark : .light)
    }
}

private struct DictationPanelPreviewHost: NSViewControllerRepresentable {
    let state: DictationPresentation
    func makeNSViewController(context: Context) -> NSViewController {
        DictationPanel.preview(state, reduceTransparency: false)
    }
    func updateNSViewController(_ controller: NSViewController, context: Context) {}
}

#Preview("Dictation · Speaking (Dark)", traits: .fixedLayout(width: 440, height: 140)) {
    DictationPreviewCanvas(state: .listening(level: 0.65, warning: false, microphone: "MacBook Pro Microphone"), dark: true)
}

#Preview("Dictation · Quiet (Dark)", traits: .fixedLayout(width: 440, height: 140)) {
    DictationPreviewCanvas(state: .listening(level: 0.02, warning: false, microphone: "MacBook Pro Microphone"), dark: true)
}

#Preview("Dictation · Speaking (Light)", traits: .fixedLayout(width: 440, height: 140)) {
    DictationPreviewCanvas(state: .listening(level: 0.65, warning: false, microphone: "MacBook Pro Microphone"), dark: false)
}

#Preview("Dictation · Near time limit", traits: .fixedLayout(width: 440, height: 140)) {
    DictationPreviewCanvas(state: .listening(level: 0.82, warning: true, microphone: "MacBook Pro Microphone"), dark: true)
}

#Preview("Dictation · Polishing", traits: .fixedLayout(width: 240, height: 140)) {
    DictationPreviewCanvas(state: .polishing, dark: true)
}

#Preview("Dictation · Pasted", traits: .fixedLayout(width: 260, height: 140)) {
    DictationPreviewCanvas(state: .pasted, dark: true)
}

#Preview("Dictation · No speech (switchable)", traits: .fixedLayout(width: 500, height: 140)) {
    DictationPreviewCanvas(state: .noSpeech(microphone: "Jabra Evolve2 65", canSwitchMicrophone: true), dark: true)
}
#endif
