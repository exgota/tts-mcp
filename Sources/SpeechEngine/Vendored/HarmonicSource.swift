// Vendored from github.com/mattmireles/kokoro-coreml@6b3bbac, swift/Sources/KokoroPipeline/HarmonicSource.swift (Apache-2.0, see LICENSE).
// Trimmed to the frame-rate path this runtime uses.

import Accelerate
import Foundation

/// Parameters matching the Kokoro Generator configuration.
///
/// Source: ``kokoro/istftnet.py`` Generator.__init__
enum HarmonicConstants {
    /// Audio sample rate in Hz.
    static let sampleRate: Double = 24000.0
    /// F0 upsample factor = prod(upsample_rates) * gen_istft_hop_size = 10*6*5 = 300.
    static let upsampleScale: Int = 300
    /// `har` has `upsampleScale / stftHop` frames per x_pre frame plus one
    /// (60 per 80 Hz frame: 144,001 frames for 2,400).
    static var stftFramesPerXPreFrame: Int { upsampleScale / stftHop }
    /// Number of harmonic overtones above fundamental. Total harmonics = harmonicNum + 1 = 9.
    static let harmonicNum: Int = 8
    /// Total number of harmonic components (fundamental + overtones).
    static let harmonicDim: Int = 9
    /// Amplitude of sine source signal.
    static let sineAmp: Float = 0.1
    /// Std of additive Gaussian noise for voiced regions.
    static let noiseStd: Float = 0.003
    /// F0 threshold (Hz) for voiced/unvoiced classification.
    static let voicedThreshold: Float = 10.0
    /// STFT window size (n_fft).
    static let stftNfft: Int = 20
    /// STFT hop length.
    static let stftHop: Int = 5
    /// STFT frequency bins = n_fft / 2 + 1.
    static let stftFreqBins: Int = 11
    /// Output har channels = 2 * freq_bins (magnitude + phase).
    static let harChannels: Int = 22
}

/// Cached fixed STFT basis for Kokoro's 20-point Hann-window transform.
///
/// `stftTransform(_:)` runs on every synthesis call and the basis never changes,
/// so constructing it once avoids repeated trigonometry and enables vectorized
/// decimated dot products through `vDSP_desamp`.
private enum HarmonicSTFTBasis {
    static let window: [Float] = {
        let nfft = HarmonicConstants.stftNfft
        var values = [Float](repeating: 0, count: nfft)
        for n in 0..<nfft {
            values[n] = 0.5 * (1.0 - cos(2.0 * Float.pi * Float(n) / Float(nfft)))
        }
        return values
    }()

    static let real: [Float] = {
        buildBasis(imaginary: false)
    }()

    static let imaginary: [Float] = {
        buildBasis(imaginary: true)
    }()

    private static func buildBasis(imaginary: Bool) -> [Float] {
        let nfft = HarmonicConstants.stftNfft
        let freqBins = HarmonicConstants.stftFreqBins
        let twoPiOverN = 2.0 * Float.pi / Float(nfft)
        var basis = [Float](repeating: 0, count: freqBins * nfft)

        for k in 0..<freqBins {
            for n in 0..<nfft {
                let angle = twoPiOverN * Float(k) * Float(n)
                let trig = imaginary ? -sin(angle) : cos(angle)
                basis[k * nfft + n] = window[n] * trig
            }
        }
        return basis
    }
}

/// Generate harmonic sine waves directly from bucket-frame F0 values.
///
/// ``buildHarComponents(f0Padded:linearWeights:linearBias:seed:)`` previously
/// expanded F0 by 300x, then ``sineGen`` immediately downsampled phase
/// increments back to one value per original F0 frame. For this exact
/// nearest-neighbor geometry, the downsampled phase increment for frame `i` is
/// the original `f0Padded[i] * harmonic / sampleRate`. This fast path preserves
/// the old waveform while avoiding the redundant phase upsample/downsample
/// work. The final sine/noise stream is still generated at audio-sample
/// resolution because the downstream STFT consumes the full source waveform.
func sineGenFromF0Frames(
    f0Frames: [Float],
    linearWeights: [Float],
    linearBias: Float,
    seed: UInt64? = nil,
    noise: consuming [Float]? = nil
) -> [Float] {
    let frameCount = f0Frames.count
    let scale = HarmonicConstants.upsampleScale
    let L = frameCount * scale
    let dim = HarmonicConstants.harmonicDim
    let sr = HarmonicConstants.sampleRate
    let sineAmp = HarmonicConstants.sineAmp
    let noiseStd = HarmonicConstants.noiseStd
    let threshold = HarmonicConstants.voicedThreshold

    guard frameCount > 0 else { return [] }

    // Legacy RNG draws: the initial-phase perturbation of the overtones lived at
    // sample 0 of the old nearest-neighbour geometry and is not sampled by the
    // align_corners=false downsample point, but the draws are kept so a seed
    // still yields the same stream. Consumed in order before the fan-out.
    var rng: RandomNumberGenerator = seed.map { SeededRNG(seed: $0) as RandomNumberGenerator } ?? SystemRandomNumberGenerator()
    for _ in 1..<dim {
        _ = Double.random(in: 0..<1, using: &rng)
    }

    // Voiced/unvoiced mask and noise amplitude per sample, shared by all harmonics.
    let unvoicedNoiseAmp = sineAmp / 3.0
    var uvMask = [Float](repeating: 0, count: L)
    var noiseAmp = [Float](repeating: 0, count: L)
    for (frame, f0) in f0Frames.enumerated() {
        let uv: Float = f0 > threshold ? 1.0 : 0.0
        let amp = uv * noiseStd + (1.0 - uv) * unvoicedNoiseAmp
        let start = frame * scale
        for j in 0..<scale {
            uvMask[start + j] = uv
            noiseAmp[start + j] = amp
        }
    }

    // Stage 1, concurrent: one task per harmonic plus one task generating the
    // Gaussian noise for all harmonics (it depends on nothing the harmonics
    // compute). Each harmonic keeps its Double-precision phase integrator at
    // frame rate and streams the sample-rate work through a small scratch
    // chunk, so the working set stays in cache and nothing full-length is
    // allocated per task.
    let totalNoise = dim * L
    // `noise`: the same draws made ahead of time (`harmonicNoise`), so the
    // ~28 ms (M1, 30 s) generation is off the critical path. Ignored if the
    // length does not match.
    var gaussianNoise = (consume noise) ?? []
    let pregenerated = gaussianNoise.count == totalNoise
    if !pregenerated { gaussianNoise = [Float](repeating: 0, count: totalNoise) }
    var sineWaves = [Float](repeating: 0, count: dim * L)
    let twoPiTimesScale = 2.0 * Double.pi * Double(scale)
    let chunk = 65_536
    sineWaves.withUnsafeMutableBufferPointer { sinePtr in
        gaussianNoise.withUnsafeMutableBufferPointer { noisePtr in
            DispatchQueue.concurrentPerform(iterations: dim + 1) { task in
                if task == dim {
                    if !pregenerated { generateGaussianNoise(into: noisePtr, seed: seed) }
                    return
                }
                let h = task
                let invSr = Double(h + 1) / sr
                var radDS = [Double](repeating: 0, count: frameCount)
                var cumPhase = [Double](repeating: 0, count: frameCount)
                var phaseScaled = [Double](repeating: 0, count: frameCount)
                for t in 0..<frameCount {
                    let r = (Double(f0Frames[t]) * invSr).truncatingRemainder(dividingBy: 1.0)
                    radDS[t] = r < 0 ? r + 1.0 : r
                }
                cumPhase[0] = radDS[0]
                for t in 1..<frameCount {
                    cumPhase[t] = cumPhase[t - 1] + radDS[t]
                }
                vDSP_vsmulD(cumPhase, 1, [twoPiTimesScale], &phaseScaled, 1, vDSP_Length(frameCount))

                // Same interpolation as linearInterpolateInto, evaluated per chunk with
                // vDSP (ramp, clamp, linear interpolation), then the sine taken in
                // Float on the phase reduced to [0, 1) cycles in Double: the scalar
                // Double loop and Double vvsin cost ~22 ms of a 30 s clip on an A14.
                // Error ~1e-7 against the Double form (far below the fp16 the
                // generator reads); testSineGenMatchesSequentialReferenceAcrossChunkBoundary.
                let srcLen = Double(frameCount)
                let ratio = srcLen / Double(L)
                var padded = phaseScaled + [phaseScaled[frameCount - 1]]   // vlint reads index + 1
                var idx = [Double](repeating: 0, count: chunk)
                var phaseUp = [Double](repeating: 0, count: chunk)
                var whole = [Double](repeating: 0, count: chunk)
                var frac = [Float](repeating: 0, count: chunk)
                var floatSines = [Float](repeating: 0, count: chunk)
                var lo = 0.0, hi = srcLen - 1
                var invTwoPi = 1.0 / (2.0 * Double.pi)
                var two: Float = 2
                var ampScalar = sineAmp
                let sineBase = sinePtr.baseAddress!.advanced(by: h * L)
                var a = 0
                while a < L {
                    let b = min(a + chunk, L)
                    let n = b - a
                    var start = (Double(a) + 0.5) * ratio - 0.5, step = ratio
                    vDSP_vrampD(&start, &step, &idx, 1, vDSP_Length(n))
                    vDSP_vclipD(idx, 1, &lo, &hi, &idx, 1, vDSP_Length(n))
                    vDSP_vlintD(&padded, idx, 1, &phaseUp, 1, vDSP_Length(n), vDSP_Length(frameCount + 1))
                    vDSP_vsmulD(phaseUp, 1, &invTwoPi, &phaseUp, 1, vDSP_Length(n))   // cycles
                    var count32 = Int32(n)
                    vvfloor(&whole, phaseUp, &count32)
                    vDSP_vsubD(whole, 1, phaseUp, 1, &phaseUp, 1, vDSP_Length(n))      // [0, 1)
                    vDSP_vdpsp(phaseUp, 1, &frac, 1, vDSP_Length(n))
                    vDSP_vsmul(frac, 1, &two, &frac, 1, vDSP_Length(n))
                    vvsinpif(&floatSines, frac, &count32)                               // sin(2*pi*frac)
                    vDSP_vsmul(floatSines, 1, &ampScalar, sineBase.advanced(by: a), 1, vDSP_Length(n))
                    a = b
                }
            }

            // Stage 2, concurrent per harmonic: voiced sine plus amplitude-scaled noise, per chunk.
            uvMask.withUnsafeBufferPointer { uvPtr in
                noiseAmp.withUnsafeBufferPointer { ampPtr in
                    DispatchQueue.concurrentPerform(iterations: dim) { h in
                        var maskedSine = [Float](repeating: 0, count: chunk)
                        var scaledNoise = [Float](repeating: 0, count: chunk)
                        let sineBase = sinePtr.baseAddress!.advanced(by: h * L)
                        let noiseBase = UnsafePointer(noisePtr.baseAddress!.advanced(by: h * L))
                        var a = 0
                        while a < L {
                            let n = min(chunk, L - a)
                            vDSP_vmul(sineBase.advanced(by: a), 1, uvPtr.baseAddress!.advanced(by: a), 1, &maskedSine, 1, vDSP_Length(n))
                            vDSP_vmul(noiseBase.advanced(by: a), 1, ampPtr.baseAddress!.advanced(by: a), 1, &scaledNoise, 1, vDSP_Length(n))
                            vDSP_vadd(maskedSine, 1, scaledNoise, 1, sineBase.advanced(by: a), 1, vDSP_Length(n))
                            a += n
                        }
                    }
                }
            }
        }
    }
    assert(linearWeights.count == dim, "Linear weights must have \(dim) elements")
    var merged = [Float](repeating: 0, count: L)
    linearWeights.withUnsafeBufferPointer { weightsPtr in
        sineWaves.withUnsafeBufferPointer { sinePtr in
            merged.withUnsafeMutableBufferPointer { mergedPtr in
                vDSP_mmul(
                    weightsPtr.baseAddress!, 1,
                    sinePtr.baseAddress!, 1,
                    mergedPtr.baseAddress!, 1,
                    1,
                    vDSP_Length(L),
                    vDSP_Length(dim)
                )
            }
        }
    }
    var bias = linearBias
    vDSP_vsadd(merged, 1, &bias, &merged, 1, vDSP_Length(L))
    var tanhCount = Int32(L)
    vvtanhf(&merged, merged, &tanhCount)

    return merged
}

/// The Gaussian noise `sineGenFromF0Frames` draws for `f0FrameCount` frames
/// (harmonic-major, dim × frames × upsampleScale), made ahead of time: it depends
/// only on the seed and the length, so the executor starts it while F0Ntrain runs.
func harmonicNoise(f0FrameCount: Int, seed: UInt64?) -> [Float] {
    var noise = [Float](repeating: 0, count: HarmonicConstants.harmonicDim * f0FrameCount * HarmonicConstants.upsampleScale)
    noise.withUnsafeMutableBufferPointer { generateGaussianNoise(into: $0, seed: seed) }
    return noise
}

/// Forward STFT matching ``TorchSTFT.transform`` / ``CustomSTFT.transform``.
///
/// Parameters: n_fft=20, hop=5, Hann window, center=True (replicate padding).
///
/// - Parameter signal: Real-valued signal, length S.
/// - Returns: Tuple of (magnitude, phase), each with shape (freqBins, nFrames)
///            where freqBins = 11, nFrames depends on signal length.
///            Stored as flat arrays in frequency-major order (freq outer, time inner).
func stftTransform(_ signal: [Float]) -> (magnitude: [Float], phase: [Float]) {
    let nfft = HarmonicConstants.stftNfft   // 20
    let hop = HarmonicConstants.stftHop     // 5
    let freqBins = HarmonicConstants.stftFreqBins // 11
    let padLen = nfft / 2                   // 10

    // Center padding (replicate mode, matching PyTorch)
    var padded = [Float](repeating: signal.first ?? 0, count: padLen)
    padded.reserveCapacity(signal.count + 2 * padLen)
    padded += signal
    padded += [Float](repeating: signal.last ?? 0, count: padLen)

    // Number of frames
    let paddedLen = padded.count
    let nFrames = (paddedLen - nfft) / hop + 1

    // Compute STFT rows with decimated FIR dot products. This is equivalent to
    // the scalar loop over frames/bins, but keeps the hot loop inside vDSP.
    // Bins run in parallel (each writes only its own rows): one after another
    // they cost ~45 ms of a 30 s clip on an A14, mostly on the critical path.
    var magnitude = [Float](repeating: 0, count: freqBins * nFrames)
    var phase = [Float](repeating: 0, count: freqBins * nFrames)
    let frameCount = vDSP_Length(nFrames)

    padded.withUnsafeBufferPointer { paddedPtr in
        HarmonicSTFTBasis.real.withUnsafeBufferPointer { realBasisPtr in
            HarmonicSTFTBasis.imaginary.withUnsafeBufferPointer { imagBasisPtr in
                magnitude.withUnsafeMutableBufferPointer { magnitudePtr in
                    phase.withUnsafeMutableBufferPointer { phasePtr in
                        let magBase = magnitudePtr.baseAddress!, phaseBase = phasePtr.baseAddress!
                        DispatchQueue.concurrentPerform(iterations: freqBins) { k in
                            var real = [Float](repeating: 0, count: nFrames)
                            var imag = [Float](repeating: 0, count: nFrames)
                            var magSquared = [Float](repeating: 0, count: nFrames)
                            var eps = Float(1e-14)
                            var vectorCount = Int32(nFrames)
                            let rowOffset = k * nFrames
                            vDSP_desamp(paddedPtr.baseAddress!, vDSP_Stride(hop), realBasisPtr.baseAddress! + k * nfft,
                                        &real, frameCount, vDSP_Length(nfft))
                            if k == 0 || k == freqBins - 1 {
                                // DC and Nyquist: the imaginary part is exactly zero.
                                // Keep +0.0 rather than dot-multiplying a zero filter,
                                // which yields -0.0 against negative samples and makes
                                // atan2 report -pi where torch.stft reports +pi. The
                                // imaginary basis rows for these bins are never read.
                            } else {
                                vDSP_desamp(paddedPtr.baseAddress!, vDSP_Stride(hop), imagBasisPtr.baseAddress! + k * nfft,
                                            &imag, frameCount, vDSP_Length(nfft))
                            }
                            vDSP_vsq(real, 1, &magSquared, 1, frameCount)
                            vDSP_vma(imag, 1, imag, 1, magSquared, 1, &magSquared, 1, frameCount)
                            let magnitudeRow = magBase + rowOffset
                            vDSP_vsadd(magSquared, 1, &eps, magnitudeRow, 1, frameCount)
                            vvsqrtf(magnitudeRow, magnitudeRow, &vectorCount)
                            vvatan2f(phaseBase + rowOffset, imag, real, &vectorCount)
                        }
                    }
                }
            }
        }
    }

    return (magnitude: magnitude, phase: phase)
}

/// Harmonic source features for the generator: (22, frames), channel-major, magnitude then phase.
func buildHarmonicSource(
    f0Padded: [Float], linearWeights: [Float], linearBias: Float, seed: UInt64, noise: [Float]
) -> (har: [Float], frames: Int) {
    let source = sineGenFromF0Frames(
        f0Frames: f0Padded, linearWeights: linearWeights, linearBias: linearBias, seed: seed, noise: noise)
    let (magnitude, phase) = stftTransform(source)
    return (magnitude + phase, magnitude.count / HarmonicConstants.stftFreqBins)
}

/// Seeded RNG for reproducible benchmarks.
///
/// The raw xorshift64 step has an absorbing zero state: seeding with 0 made
/// every draw return 0 forever. Through Box-Muller that turned the HNSF
/// "Gaussian" noise into a deterministic DC + Nyquist impulse train — no
/// broadband noise at all — which is exactly what the CS1 perceptual
/// evaluation clips (rendered with --seed 0) suffered from on 2026-07-14.
/// SplitMix64 scrambles any seed, including 0 and other small values, into a
/// well-distributed nonzero xorshift state.
struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        // SplitMix64 finalizer (Steele et al., "Fast Splittable PRNGs").
        var z = seed &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        self.state = z == 0 ? 0x9E37_79B9_7F4A_7C15 : z
    }

    mutating func next() -> UInt64 {
        // xorshift64
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

/// Box-Muller Gaussian noise into `buffer` (its full count): the same draw order
/// and per-value arithmetic as before, streamed through a scratch chunk of
/// pairs so no full-length temporaries are allocated; the pair interleave is
/// two strided vDSP multiplies.
func generateGaussianNoise(into buffer: UnsafeMutableBufferPointer<Float>, seed: UInt64? = nil) {
    let count = buffer.count
    var rng = SeededRNG(seed: seed ?? UInt64.random(in: 0..<UInt64.max))
    let pairCount = (count + 1) / 2
    guard pairCount > 0 else { return }
    // The RNG stream is sequential but cheap; the log/sqrt/cos/sin are not.
    // Draw every raw value in order first, then transform chunks in parallel:
    // same values, same per-element arithmetic, bit-identical output. Single-
    // threaded it ran past F0Ntrain on an A14 and stalled the hn-NSF thread.
    var raw = [UInt32](repeating: 0, count: 2 * pairCount)
    raw.withUnsafeMutableBufferPointer { r in
        for i in 0..<pairCount {
            r[2 * i] = UInt32(truncatingIfNeeded: rng.next() & 0xFFFFFF)
            r[2 * i + 1] = UInt32(truncatingIfNeeded: rng.next() & 0xFFFFFF)
        }
    }
    let chunkPairs = 32_768
    let out = buffer.baseAddress!
    raw.withUnsafeBufferPointer { r in
        DispatchQueue.concurrentPerform(iterations: (pairCount + chunkPairs - 1) / chunkPairs) { c in
            let p0 = c * chunkPairs
            let n = min(chunkPairs, pairCount - p0)
            let scale = Float(0xFFFFFF)
            let tiny = Float.ulpOfOne
            var minusTwo = Float(-2.0)
            var twoPi = Float(2.0 * Float.pi)
            var u1 = [Float](repeating: 0, count: n), u2 = [Float](repeating: 0, count: n)
            var radii = [Float](repeating: 0, count: n), theta = [Float](repeating: 0, count: n)
            var cosTheta = [Float](repeating: 0, count: n), sinTheta = [Float](repeating: 0, count: n)
            for i in 0..<n {
                u1[i] = max(tiny, Float(r[2 * (p0 + i)]) / scale)
                u2[i] = Float(r[2 * (p0 + i) + 1]) / scale
            }
            var n32 = Int32(n)
            vvlogf(&radii, u1, &n32)
            vDSP_vsmul(radii, 1, &minusTwo, &radii, 1, vDSP_Length(n))
            vvsqrtf(&radii, radii, &n32)
            vDSP_vsmul(u2, 1, &twoPi, &theta, 1, vDSP_Length(n))
            vvcosf(&cosTheta, theta, &n32)
            vvsinf(&sinTheta, theta, &n32)
            // buffer[2i] = radii * cos, buffer[2i + 1] = radii * sin (an odd count drops the last sin).
            vDSP_vmul(radii, 1, cosTheta, 1, out.advanced(by: 2 * p0), 2, vDSP_Length(n))
            let sinCount = min(n, count / 2 - p0)
            if sinCount > 0 {
                vDSP_vmul(radii, 1, sinTheta, 1, out.advanced(by: 2 * p0 + 1), 2, vDSP_Length(sinCount))
            }
        }
    }
}

