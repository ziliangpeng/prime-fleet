/// Capped peak normalization + Float32→Int16 WAV encoding (issue #163): a
/// pure, testable helper that turns recorded 32-bit float samples into a
/// standard RIFF/WAVE file of `sampleRate` Hz, mono, 16-bit signed integer
/// PCM — the format `WAVAudio.analyze`, `AVAudioPlayer` and
/// OpenAI-compatible `/audio/transcriptions` endpoints all expect. Built-in
/// laptop microphones often capture speech around -50 dBFS; quantizing that
/// directly to 16-bit integers would keep only ~6–7 effective bits of
/// resolution, so the recorder captures 32-bit float PCM instead (full
/// dynamic range) and this helper applies a capped peak gain on stop.
import Foundation

public enum VoiceAudioNormalizer {
    /// The normalization target peak: -3 dBFS — loud, but with headroom.
    public static let targetPeak: Float = 0.70794578
    /// Peaks below this (-80 dBFS) are noise or silence and stay untouched,
    /// so true silence is never boosted into loud noise.
    public static let noiseFloor: Float = 1e-4
    /// The maximum applied gain: +48 dB.
    public static let maxGain: Float = 251.18864

    /// The gain that brings `peak` up to `targetPeak`: no gain for what is
    /// already at or above the target (loud clips are never amplified into
    /// clipping) and none below the noise floor; everything in between is
    /// boosted, capped at `maxGain`.
    public static func gain(forPeak peak: Float) -> Float {
        if peak < noiseFloor || peak >= targetPeak {
            return 1.0
        }
        return min(targetPeak / peak, maxGain)
    }

    /// Converts float samples into a standard 44-byte-header 16-bit signed
    /// little-endian mono PCM WAV: each sample is scaled by the capped peak
    /// gain, clamped to [-1, 1] and rounded to the nearest `Int16`, so even
    /// a full-scale float input never overflows.
    public static func normalizeToPCM16WAV(samples: [Float], sampleRate: Int) -> Data {
        let peak = samples.reduce(0) { max($0, abs($1)) }
        let gain = Self.gain(forPeak: peak)

        let frameCount = samples.count
        let dataLength = frameCount * 2
        var wav = Data(capacity: 44 + dataLength)
        wav.append(contentsOf: Array("RIFF".utf8))
        appendLE32(&wav, UInt32(36 + dataLength))
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8))
        appendLE32(&wav, 16)
        appendLE16(&wav, 1)  // PCM
        appendLE16(&wav, 1)  // mono
        appendLE32(&wav, UInt32(sampleRate))
        appendLE32(&wav, UInt32(sampleRate * 2))  // byte rate
        appendLE16(&wav, 2)  // block align
        appendLE16(&wav, 16)  // bits per sample
        wav.append(contentsOf: Array("data".utf8))
        appendLE32(&wav, UInt32(dataLength))
        for sample in samples {
            let scaled = max(-1.0, min(1.0, sample * gain))
            appendLE16(&wav, UInt16(bitPattern: Int16((scaled * 32767.0).rounded())))
        }
        return wav
    }

    private static func appendLE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8(value >> 8))
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }
}
