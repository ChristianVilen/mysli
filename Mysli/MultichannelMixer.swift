import Accelerate
import AVFAudio

/// Sums the channels of an input with more than two channels into mono. Mono and stereo pass unchanged.
/// AVAudioConverter makes silence from a discrete channel layout, also with `downmix`.
struct MultichannelMixer {
    enum Failure: Error { case format }

    private var splitter: AVAudioConverter?

    static func discreteLayout(channels: AVAudioChannelCount) -> AVAudioChannelLayout? {
        AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels)
    }

    /// A sum, not an average: usually one input is live, and an average would make it too quiet.
    mutating func mono(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let channelCount = input.format.channelCount
        guard channelCount > 2 else { return input }
        if splitter?.inputFormat != input.format {
            guard let layout = Self.discreteLayout(channels: channelCount) else { throw Failure.format }
            splitter = AVAudioConverter(from: input.format, to: AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: input.format.sampleRate,
                interleaved: false, channelLayout: layout))
        }
        guard let splitter,
              let split = AVAudioPCMBuffer(pcmFormat: splitter.outputFormat, frameCapacity: input.frameLength),
              let format = AVAudioFormat(standardFormatWithSampleRate: input.format.sampleRate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: input.frameLength) else {
            throw Failure.format
        }
        try splitter.convert(to: split, from: input)
        mono.frameLength = split.frameLength

        let channels = split.floatChannelData!
        let sum = mono.floatChannelData![0]
        let count = vDSP_Length(split.frameLength)
        vDSP_vadd(channels[0], 1, channels[1], 1, sum, 1, count)
        for channel in 2..<Int(channelCount) {
            vDSP_vadd(sum, 1, channels[channel], 1, sum, 1, count)
        }
        var low: Float = -1, high: Float = 1
        vDSP_vclip(sum, 1, &low, &high, sum, 1, count)
        return mono
    }
}
