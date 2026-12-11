#if DEBUG
import AppKit
import SwiftUI

#Preview("Dictation · Listening", traits: .fixedLayout(width: 154, height: 42)) {
    DictationPanel.preview(.listening(level: 0.6, warning: false, microphone: nil))
}

#Preview("Dictation · Near time limit", traits: .fixedLayout(width: 154, height: 42)) {
    DictationPanel.preview(.listening(level: 0.82, warning: true, microphone: nil))
}

#Preview("Dictation · Transcribing", traits: .fixedLayout(width: 96, height: 42)) {
    DictationPanel.preview(.transcribing)
}

#Preview("Dictation · Polishing", traits: .fixedLayout(width: 96, height: 42)) {
    DictationPanel.preview(.polishing)
}

#Preview("Dictation · Pasted", traits: .fixedLayout(width: 112, height: 42)) {
    DictationPanel.preview(.pasted)
}

#Preview("Dictation · No speech (switchable)", traits: .fixedLayout(width: 410, height: 42)) {
    DictationPanel.preview(.noSpeech(microphone: "Jabra Evolve2 65", canSwitchMicrophone: true))
}

#Preview("Dictation · Unavailable", traits: .fixedLayout(width: 186, height: 42)) {
    DictationPanel.preview(.error)
}
#endif
