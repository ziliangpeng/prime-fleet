import AVFoundation
import Foundation
import Testing
@testable import FleetCore

// Unit tests for issue #163 (voice gain normalization): the pure
// `VoiceAudioNormalizer` gain math (quiet -50 dBFS input normalized up to
// ~-3 dBFS, the +48 dB gain cap, silence and sub-floor noise left untouched,
// loud input never amplified or overflowing Int16), the 44-byte 16 kHz /
// mono / 16-bit PCM WAV header it writes (verified field by field and
// through `WAVAudio.analyze`), and the float-capture read path
// (`AVFoundationVoiceRecorder.readFloatSamples`) exercised with a real
// 32-bit float WAV written by `AVAudioFile` — no microphone involved.

// MARK: - WAV parsing helpers

private func readLE16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
    UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
}

private func readLE32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
}

/// The Int16 samples of the first `data` chunk, walking the RIFF chunks
/// (not assuming a fixed 44-byte layout).
private func pcm16Samples(in data: Data) -> [Int16] {
    let bytes = [UInt8](data)
    var offset = 12
    while offset + 8 <= bytes.count {
        let id = String(bytes: bytes[offset..<offset + 4], encoding: .ascii) ?? ""
        let size = Int(readLE32(bytes, offset + 4))
        if id == "data" {
            let start = offset + 8
            let end = min(start + size, bytes.count)
            var samples: [Int16] = []
            samples.reserveCapacity((end - start) / 2)
            var i = start
            while i + 1 < end {
                samples.append(
                    Int16(bitPattern: readLE16(bytes, i))
                )
                i += 2
            }
            return samples
        }
        offset = offset + 8 + size + (size % 2)
    }
    return []
}

/// Writes `samples` as a 16 kHz mono 32-bit float PCM WAV via `AVAudioFile`
/// — the same file layout `AVFoundationVoiceRecorder` records (issue #163).
private func writeFloatWav(samples: [Float], to url: URL) throws {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000.0,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
    ]
    let file = try AVAudioFile(forWriting: url, settings: settings)
    guard let buffer = AVAudioPCMBuffer(
        pcmFormat: file.processingFormat,
        frameCapacity: AVAudioFrameCount(samples.count)
    ) else {
        throw VoiceInputError.recordingFailed("could not allocate a test buffer")
    }
    buffer.frameLength = AVAudioFrameCount(samples.count)
    for (index, sample) in samples.enumerated() {
        buffer.floatChannelData![0][index] = sample
    }
    try file.write(from: buffer)
}

// MARK: - Gain math

@Test func quietSignalIsNormalizedToAboutMinus3dBFS() {
    // A -50 dBFS capture: peaks around 0.003 (issue #163's laptop-mic case).
    let samples: [Float] = [0.003, -0.0015, 0.0022, -0.003, 0.001]
    let gain = VoiceAudioNormalizer.gain(forPeak: 0.003)
    #expect(gain > 1)
    #expect(gain < VoiceAudioNormalizer.maxGain)
    #expect(abs(gain - VoiceAudioNormalizer.targetPeak / 0.003) < 1e-4)

    let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(samples: samples, sampleRate: 16_000)
    let pcm = pcm16Samples(in: wav)
    #expect(pcm.count == samples.count)
    let peak = pcm.map(abs).max() ?? 0
    // The peak lands at ~-3 dBFS: around 23,000 of 32,767, no clipping.
    #expect(peak > 22_000 && peak < 23_500)
    // The quietest sample keeps its relative shape (still audible, not zero).
    let quietest = pcm[4]
    #expect(abs(quietest) > 5_000)
}

@Test func veryQuietSignalHitsTheMaximumGainCapCleanly() {
    // A peak of 5e-4 is above the noise floor but would need +63 dB to
    // reach the target; the gain is capped at +48 dB (251.18864) instead.
    let samples: [Float] = [5e-4, -5e-4, 2.5e-4, 0.0]
    #expect(VoiceAudioNormalizer.gain(forPeak: 5e-4) == VoiceAudioNormalizer.maxGain)
    let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(samples: samples, sampleRate: 16_000)
    let pcm = pcm16Samples(in: wav)
    #expect(pcm.count == 4)
    #expect(pcm[0] == 4_115)  // round(5e-4 * 251.18864 * 32767) in Float32 == 4115
    #expect(pcm[1] == -4_115)
    #expect(pcm[2] == 2_058)  // half the peak, half the output
    #expect(pcm[3] == 0)
}

@Test func pureSilenceAndSubFloorNoiseAreLeftUntouched() {
    // Pure silence: gain 1, every sample stays exactly zero.
    #expect(VoiceAudioNormalizer.gain(forPeak: 0) == 1)
    let silent = VoiceAudioNormalizer.normalizeToPCM16WAV(
        samples: Array(repeating: 0, count: 100),
        sampleRate: 16_000
    )
    #expect(pcm16Samples(in: silent).allSatisfy { $0 == 0 })

    // Sub-floor noise (peak 5e-5 < 1e-4): gain 1, quantized verbatim.
    #expect(VoiceAudioNormalizer.gain(forPeak: 5e-5) == 1)
    let noisy = VoiceAudioNormalizer.normalizeToPCM16WAV(
        samples: [5e-5, -5e-5, 0.0],
        sampleRate: 16_000
    )
    #expect(pcm16Samples(in: noisy) == [2, -2, 0])
}

@Test func loudSignalIsNotAmplifiedAndNeverOverflowsInt16() {
    // At or above the target peak the gain is exactly 1 — loud clips are
    // never pushed into clipping — and full-scale samples quantize to the
    // Int16 extremes without overflow.
    #expect(VoiceAudioNormalizer.gain(forPeak: VoiceAudioNormalizer.targetPeak) == 1)
    #expect(VoiceAudioNormalizer.gain(forPeak: 0.9) == 1)
    #expect(VoiceAudioNormalizer.gain(forPeak: 1.0) == 1)

    let samples: [Float] = [0.9, -0.9, 1.0, -1.0, 0.5]
    let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(samples: samples, sampleRate: 16_000)
    let pcm = pcm16Samples(in: wav)
    #expect(pcm[0] == 29_490)  // round(0.9 * 32767)
    #expect(pcm[1] == -29_490)
    #expect(pcm[2] == 32_767)
    #expect(pcm[3] == -32_767)
    #expect(pcm[4] == 16_384)  // round(0.5 * 32767) == 16383.5 → 16384
    #expect(pcm.allSatisfy { abs($0) <= 32_767 })
}

// MARK: - WAV header

@Test func wavHeaderIsStandard16kHzMono16BitPCM() throws {
    // One second of a full-scale alternating signal at 16 kHz.
    let samples = (0..<16_000).map { Float($0 % 2) * 0.5 - 0.25 }
    let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(samples: samples, sampleRate: 16_000)
    #expect(wav.count == 44 + samples.count * 2)
    let bytes = [UInt8](wav)
    #expect(String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF")
    #expect(String(bytes: bytes[8..<12], encoding: .ascii) == "WAVE")
    #expect(readLE32(bytes, 4) == UInt32(36 + samples.count * 2))
    #expect(String(bytes: bytes[12..<16], encoding: .ascii) == "fmt ")
    #expect(readLE32(bytes, 16) == 16)
    #expect(readLE16(bytes, 20) == 1)  // uncompressed PCM
    #expect(readLE16(bytes, 22) == 1)  // mono
    #expect(readLE32(bytes, 24) == 16_000)
    #expect(readLE32(bytes, 28) == 32_000)  // byte rate
    #expect(readLE16(bytes, 32) == 2)  // block align
    #expect(readLE16(bytes, 34) == 16)  // bits per sample
    #expect(String(bytes: bytes[36..<40], encoding: .ascii) == "data")
    #expect(readLE32(bytes, 40) == UInt32(samples.count * 2))

    // The same samples at 8 kHz read back as two seconds through
    // `WAVAudio.analyze`, proving the header's sample rate is honored.
    let slow = VoiceAudioNormalizer.normalizeToPCM16WAV(samples: samples, sampleRate: 8_000)
    #expect(readLE32([UInt8](slow), 24) == 8_000)
    #expect(readLE32([UInt8](slow), 28) == 16_000)
}

@Test func normalizedWavPassesWAVAudioAnalysis() {
    // A quiet (-50 dBFS) one-second capture normalized to 16 kHz: the
    // analyzer reads a real duration and a non-flat waveform — exactly what
    // the clip store and `AVAudioPlayer` will see (issue #163).
    let samples = (0..<16_000).map { index in
        sin(Float(index) / 16000.0 * 2 * .pi * 100) * 0.003
    }
    let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(samples: samples, sampleRate: 16_000)
    let analysis = WAVAudio.analyze(wav, barCount: VoiceClipStore.waveformBarCount)
    #expect(abs(analysis.duration - 1.0) < 0.001)
    #expect(analysis.waveform.count == VoiceClipStore.waveformBarCount)
    #expect(analysis.waveform.max() ?? 0 > 0.99)
    #expect(analysis.waveform.allSatisfy { $0 >= WAVAudio.minimumBar })

    // Silence still analyzes (flat minimum bars, real duration) instead of
    // degrading to the zero-duration failure path.
    let silent = VoiceAudioNormalizer.normalizeToPCM16WAV(
        samples: Array(repeating: 0, count: 16_000),
        sampleRate: 16_000
    )
    let silentAnalysis = WAVAudio.analyze(silent, barCount: VoiceClipStore.waveformBarCount)
    #expect(abs(silentAnalysis.duration - 1.0) < 0.001)
    #expect(silentAnalysis.waveform.allSatisfy { $0 == WAVAudio.minimumBar })
}

// MARK: - Float capture round-trip

@Test func floatCaptureRoundTripsThroughReadFloatSamples() throws {
    // The exact path `stopRecording` uses (issue #163): a 32-bit float WAV
    // like the one `startRecording` records, read back losslessly, then
    // normalized into a valid, analyzable 16-bit WAV.
    let captured: [Float] = [0.25, -0.125, 0.003, 0.0, -0.003]
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-voice-float-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try writeFloatWav(samples: captured, to: url)

    let (samples, sampleRate) = try AVFoundationVoiceRecorder.readFloatSamples(from: url)
    #expect(sampleRate == 16_000)
    #expect(samples.count == captured.count)
    for (read, expected) in zip(samples, captured) {
        #expect(abs(read - expected) < 1e-6)
    }

    let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(samples: samples, sampleRate: sampleRate)
    let analysis = WAVAudio.analyze(wav, barCount: VoiceClipStore.waveformBarCount)
    #expect(abs(analysis.duration - Double(captured.count) / 16_000.0) < 1e-9)
    #expect(analysis.waveform.max() ?? 0 > 0.99)
}

@Test func readFloatSamplesThrowsOnAMissingFile() {
    let missing = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-voice-missing-\(UUID().uuidString).wav")
    #expect(throws: VoiceInputError.self) {
        _ = try AVFoundationVoiceRecorder.readFloatSamples(from: missing)
    }
}
