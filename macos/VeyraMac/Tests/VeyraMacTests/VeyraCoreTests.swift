// SPDX-License-Identifier: GPL-3.0-only
import XCTest
import Metal
import MetalFX
import CoreVideo
import CoreMedia
import QuartzCore
@testable import VeyraMac

// MARK: - Helpers

/// Creates an IOSurface-backed NV12 (420v) buffer. `fill(x, y)` returns the luma code value.
func makeNV12(width: Int = 1920, height: Int = 1080, cb: UInt8 = 128, cr: UInt8 = 128,
              fill: (Int, Int) -> UInt8) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs: [String: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        kCVPixelBufferMetalCompatibilityKey as String: true
    ]
    CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                        attrs as CFDictionary, &pb)
    let buf = pb!
    CVPixelBufferLockBaseAddress(buf, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(buf, 0)!.assumingMemoryBound(to: UInt8.self)
    let yBpr = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
    for row in 0..<height {
        for col in 0..<width { y[row * yBpr + col] = fill(col, row) }
    }
    let uv = CVPixelBufferGetBaseAddressOfPlane(buf, 1)!.assumingMemoryBound(to: UInt8.self)
    let uvBpr = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
    for row in 0..<(height / 2) {
        for col in 0..<(width / 2) {
            uv[row * uvBpr + col * 2] = cb
            uv[row * uvBpr + col * 2 + 1] = cr
        }
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    return buf
}

/// Moving bar content: frame `i` has a bright bar at x = 40 * i over a mid-grey ramp.
func movingFrame(_ i: Int, width: Int = 1920, height: Int = 1080) -> CVPixelBuffer {
    let barX = (i * 40) % width
    return makeNV12(width: width, height: height) { x, y in
        if x >= barX && x < barX + 160 { return 220 }
        return UInt8(40 + (x + y) % 120)
    }
}

/// Simulates the engine's pacing loop: real frames at `contentFPS`, midframes after `fgLatency`,
/// display refresh at 60 Hz. Returns presented (chronoKey, isInterpolated, presentTime).
func simulatePacer(seconds: Double, contentFPS: Double, fgLatency: Double?, fgFailureEvery: Int = 0,
                   jitter: Double = 0, seed: UInt64 = 1) -> [(Double, Bool, Double)] {
    let pacer = FramePacer<Int>()
    var rng = SplitMix(seed: seed)
    var events: [(t: Double, kind: Int, seq: UInt64)] = [] // kind 0 = real, 1 = interp, 2 = interp failure
    var seq: UInt64 = 0
    var t = 0.0
    while t < seconds {
        seq += 1
        let arrival = t + (jitter > 0 ? (rng.nextDouble() - 0.5) * jitter : 0)
        events.append((arrival, 0, seq))
        if let lat = fgLatency, seq > 1 {
            let failed = fgFailureEvery > 0 && Int(seq) % fgFailureEvery == 0
            events.append((arrival + lat, failed ? 2 : 1, seq))
        }
        t += 1.0 / contentFPS
    }
    let vsyncs = stride(from: 0.0, to: seconds + 0.1, by: 1.0 / 60.0).map { $0 + 0.0003 }
    var all: [(t: Double, kind: Int, seq: UInt64)] = events
    all += vsyncs.map { ($0, 3, 0) }
    all.sort { $0.t < $1.t }

    var presented: [(Double, Bool, Double)] = []
    for e in all {
        switch e.kind {
        case 0:
            pacer.noteRealTimestamp(e.t)
            let useFG = fgLatency != nil && e.seq > 1 && pacer.interpolationUseful
            pacer.latestOnly = !useFG
            pacer.submitReal(Int(e.seq), seq: e.seq, now: e.t, interpolationRequested: useFG)
        case 1:
            pacer.submitInterpolated(-Int(e.seq), beforeSeq: e.seq, now: e.t)
        case 2:
            pacer.interpolationFailed(beforeSeq: e.seq)
        default:
            if let p = pacer.dequeue(now: e.t) {
                presented.append((p.chronoKey, p.isInterpolated, e.t))
            }
            XCTAssertLessThanOrEqual(pacer.pendingCount, 4, "pacer queue must stay bounded")
        }
    }
    return presented
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextDouble() -> Double { Double(next() >> 11) / Double(1 << 53) }
}

// MARK: - Core logic tests

final class VeyraCoreTests: XCTestCase {
    func testCubeParserValidAndMalformedCases() throws {
        let rows = """
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        let valid = "  # comment\nTITLE \"identity\"\n LUT_3D_SIZE 2\n\(rows)\n"
        let lut = try CubeLUT.parse(contents: valid)
        XCTAssertEqual(lut.size, 2)
        XCTAssertEqual(lut.rgbaFloats.count, 32)
        XCTAssertEqual(lut.rgbaFloats[0], 0.0, accuracy: 1e-5)
        XCTAssertEqual(lut.rgbaFloats[31], 1.0, accuracy: 1e-5)

        let malformed: [String] = [
            "",
            "LUT_3D_SIZE 0\n",
            "LUT_3D_SIZE 65\n",
            "LUT_3D_SIZE 2\nLUT_3D_SIZE 2\n",
            "LUT_3D_SIZE 2\n0 0 0\n",
            valid + "0 0 0\n",
            "DOMAIN_MIN 1 0 0\n" + valid,
            "DOMAIN_MAX nan 1 1\n" + valid,
            "LUT_3D_SIZE 2\nnan 0 0\n" + rows,
            "LUT_1D_SIZE 2\n" + valid,
            "LUT_3D_SIZE 2garbage\n" + rows,
            "DOMAIN_MIN 0 0 0 invalid\n" + valid
        ]
        for (idx, bad) in malformed.enumerated() {
            XCTAssertThrowsError(try CubeLUT.parse(contents: bad), "Case \(idx) should fail")
        }
    }

    func testCadenceAnalyzerDuplicateFlashAndSceneCut() {
        let analyzer = SceneCadenceAnalyzer()
        let h1 = Array(repeating: 1.0 / 16.0, count: 16)
        let r0 = analyzer.analyze(frameId: 0, histogram: h1, sad: 0, ptsUs: 0)
        XCTAssertFalse(r0.isDuplicate)
        XCTAssertFalse(r0.isSceneCut)

        let rDup = analyzer.analyze(frameId: 1, histogram: h1, sad: 0.001, ptsUs: 16_667)
        XCTAssertTrue(rDup.isDuplicate)
        XCTAssertEqual(analyzer.duplicateCount, 1)

        let rUnique = analyzer.analyze(frameId: 2, histogram: h1, sad: 0.04, ptsUs: 33_333)
        XCTAssertFalse(rUnique.isDuplicate)
        XCTAssertFalse(rUnique.isSceneCut)

        let rFlash = analyzer.analyze(frameId: 3, histogram: h1, sad: 0.20, ptsUs: 66_667)
        XCTAssertTrue(rFlash.isFlash)
        XCTAssertFalse(rFlash.isSceneCut)

        var hCut = Array(repeating: 0.0, count: 16)
        hCut[15] = 1.0
        let rCut = analyzer.analyze(frameId: 4, histogram: hCut, sad: 0.35, ptsUs: 100_000)
        XCTAssertTrue(rCut.isSceneCut)
        XCTAssertEqual(analyzer.sceneCutCount, 1)
    }

    /// 30fps content over 60Hz HDMI with a SLOW pan (unique frames differ by less than the duplicate
    /// SAD threshold) must stay 30 unique fps — never collapse to 20.
    func testCadenceSlowPanKeeps30UniqueFps() {
        let analyzer = SceneCadenceAnalyzer()
        let h = Array(repeating: 1.0 / 16.0, count: 16)
        var unique = 0
        for i in 0..<120 { // 2 s of 60 Hz capture
            let isRepeat = i % 2 == 1
            let sad = i == 0 ? 0 : (isRepeat ? 0.0003 : 0.0030) // slow pan: 0.003 < 0.0045 threshold
            let r = analyzer.analyze(frameId: UInt64(i), histogram: h, sad: sad, ptsUs: UInt64(Double(i) * 16_667))
            if !r.isDuplicate { unique += 1 }
        }
        XCTAssertEqual(unique, 60, "30 unique fps expected over 2 s")
    }

    // MARK: Frame pacing

    func testFramePacerChronologicalAMB() {
        let shown = simulatePacer(seconds: 3, contentFPS: 30, fgLatency: 0.0108)
        XCTAssertGreaterThan(shown.count, 150)
        for i in 1..<shown.count {
            XCTAssertGreaterThan(shown[i].0, shown[i - 1].0, "presentation went backwards at \(i): \(shown[i - 1].0) -> \(shown[i].0)")
        }
        // Steady state: midframe, real, midframe, real ... every vsync (smooth 60 Hz cadence).
        let steady = shown.filter { $0.2 > 0.5 }
        let interps = steady.filter { $0.1 }.count
        XCTAssertGreaterThan(Double(interps) / Double(steady.count), 0.45, "midframes must be ~half of presented frames")
        for i in 1..<steady.count {
            XCTAssertNotEqual(steady[i].1, steady[i - 1].1, "expected strict M/real alternation at \(i)")
            XCTAssertEqual(steady[i].2 - steady[i - 1].2, 1.0 / 60.0, accuracy: 0.002, "a vsync was skipped")
            if steady[i].1 { // M(A,B) sits exactly between A and B
                XCTAssertEqual(steady[i].0, steady[i - 1].0 + 0.5, accuracy: 1e-9)
            }
        }
    }

    func testFramePacerLateOrFailedMidframesNeverPresentBackwards() {
        for (lat, fail) in [(0.030, 0), (0.0108, 3), (0.019, 0), (0.045, 2)] {
            let shown = simulatePacer(seconds: 2, contentFPS: 30, fgLatency: lat, fgFailureEvery: fail)
            for i in 1..<shown.count {
                XCTAssertGreaterThan(shown[i].0, shown[i - 1].0, "lat \(lat) fail \(fail): backwards at \(i)")
            }
            let reals = Set(shown.filter { !$0.1 }.map { Int($0.0) })
            XCTAssertGreaterThan(reals.count, 50, "real frames must still be shown when midframes are late/failed")
        }
    }

    func testFramePacerRandomJitterBoundedAndMonotonic() {
        for seed in 1...20 {
            let lat = 0.006 + Double(seed % 7) * 0.004
            let shown = simulatePacer(seconds: 2, contentFPS: seed % 3 == 0 ? 60 : 30, fgLatency: lat,
                                      fgFailureEvery: seed % 5, jitter: 0.008, seed: UInt64(seed))
            for i in 1..<shown.count {
                XCTAssertGreaterThan(shown[i].0, shown[i - 1].0, "seed \(seed): backwards at \(i)")
            }
        }
    }

    func testFramePacerNoFrameGenIsLatestOnlyWithoutBacklog() {
        let pacer = FramePacer<Int>()
        pacer.latestOnly = true
        pacer.submitReal(1, seq: 1, now: 0.000, interpolationRequested: false)
        pacer.submitReal(2, seq: 2, now: 0.010, interpolationRequested: false)
        XCTAssertEqual(pacer.pendingCount, 1)
        XCTAssertEqual(pacer.dequeue(now: 0.011)?.seq, 2, "newest frame shown immediately")
        XCTAssertNil(pacer.dequeue(now: 0.012))
        // 60 fps content is never considered interpolation-worthy on a 60 Hz display.
        let shown = simulatePacer(seconds: 1, contentFPS: 60, fgLatency: 0.0108)
        XCTAssertFalse(shown.contains { $0.1 }, "no midframes for 60 fps content")
    }

    // MARK: Capture

    func testCaptureFormatScoreLocks60FpsOnUGREEN() {
        let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let yuvs: FourCharCode = 0x79757673
        // UGREEN 25854 1920x1080: 420v ranges 60.0002/50/30/20/10, yuvs ranges 10/5.
        let candidates: [(FourCharCode, Double)] = [(nv12, 60.0002), (nv12, 50), (nv12, 30), (nv12, 20), (nv12, 10), (yuvs, 10), (yuvs, 5)]
        let best = candidates.max {
            CaptureCardManager.score(width: 1920, height: 1080, subtype: $0.0, maxRate: $0.1, wantW: 1920, wantH: 1080, wantFPS: 60) <
            CaptureCardManager.score(width: 1920, height: 1080, subtype: $1.0, maxRate: $1.1, wantW: 1920, wantH: 1080, wantFPS: 60)
        }!
        XCTAssertEqual(best.0, nv12)
        XCTAssertEqual(best.1, 60.0002, accuracy: 1e-6)
        let best30 = candidates.max {
            CaptureCardManager.score(width: 1920, height: 1080, subtype: $0.0, maxRate: $0.1, wantW: 1920, wantH: 1080, wantFPS: 30) <
            CaptureCardManager.score(width: 1920, height: 1080, subtype: $1.0, maxRate: $1.1, wantW: 1920, wantH: 1080, wantFPS: 30)
        }!
        XCTAssertEqual(best30.1, 30, accuracy: 1e-6)
    }

    func testPixelBufferCopierIsExactAndNeverOverwritesInUseBuffers() {
        let src = movingFrame(3)
        let copier = PixelBufferCopier()
        guard let (dst, sig) = copier.copy(src, wantSignature: true) else { return XCTFail("copy failed") }
        XCTAssertNotNil(CVPixelBufferGetIOSurface(dst))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(dst), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, .readOnly)
        for plane in 0..<2 {
            let rows = CVPixelBufferGetHeightOfPlane(src, plane)
            let width = CVPixelBufferGetWidthOfPlane(src, plane) * (plane == 0 ? 1 : 2)
            let s = CVPixelBufferGetBaseAddressOfPlane(src, plane)!, d = CVPixelBufferGetBaseAddressOfPlane(dst, plane)!
            let sb = CVPixelBufferGetBytesPerRowOfPlane(src, plane), db = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
            for r in stride(from: 0, to: rows, by: 37) {
                XCTAssertEqual(memcmp(s + r * sb, d + r * db, width), 0, "plane \(plane) row \(r) differs")
            }
        }
        CVPixelBufferUnlockBaseAddress(src, .readOnly); CVPixelBufferUnlockBaseAddress(dst, .readOnly)

        let sigSame = copier.copy(src, wantSignature: true)!.1!
        XCTAssertEqual(sig!.sad(against: sigSame), 0, accuracy: 1e-12)
        let sigMoved = copier.copy(movingFrame(4), wantSignature: true)!.1!
        XCTAssertGreaterThan(sig!.sad(against: sigMoved), 0.0045, "a real content change must exceed the dup threshold")

        // Hold buffers (as pacer + GPU + VT would). The pool must refuse instead of recycling one in use.
        var held: [CVPixelBuffer] = [dst]
        var refused = false
        for _ in 0..<(PixelBufferCopier.maximumPoolBuffers + 4) {
            if let (b, _) = copier.copy(src, wantSignature: false) { held.append(b) } else { refused = true; break }
        }
        XCTAssertTrue(refused, "pool must cap allocations")
        XCTAssertEqual(Set(held.map { ObjectIdentifier($0) }).count, held.count, "no surface handed out twice while in use")
    }

    // MARK: Settings

    func testSettingsMigrationMovesOldUsersToPureUpscaler() throws {
        // Exact content of the settings.json written by the previous build on this Mac.
        let old = """
        {"fxaaQuality":4,"audioMonitoringEnabled":true,"showTelemetryHUD":true,"exposure":0,"saturation":1.08,
         "colorSpace":0,"fullRange":false,"hudProtectTopLeft":false,"clarity":0.18,"splitCompare":false,
         "temperature":0.02,"audioVolume":0.6,"superResolution":"MetalFX Spatial → 1440p (Retina)",
         "deduplicate60To30":true,"textureDetail":0.2,"contrast":1.06,"edrBoost":0.4,"hudProtectTopRight":true,
         "sharpen":0,"highlights":0,"hudProtectBottomRight":false,"masterEnabled":true,"denoiseLuma":0.2,
         "splitPosition":0.5,"lutPath":"","denoiseChroma":0.35,"frameGen":"Off (Lowest Latency)","lutStrength":1,
         "shadows":0.06,"hudProtectBottomLeft":true,"tint":0,"vibrance":0.15,"denoiseEnabled":true,"dehaze":0.14}
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("veyra-old-settings-\(UUID()).json")
        try old.data(using: .utf8)!.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let s = try XCTUnwrap(VeyraViewModel.loadSettings(from: url))
        XCTAssertEqual(s.schemaVersion, EnhancementSettings.currentSchemaVersion)
        XCTAssertEqual(s.frameGen, .off)
        XCTAssertFalse(s.deduplicate60To30)
        XCTAssertFalse(s.denoiseEnabled)
        XCTAssertEqual(s.fxaaQuality, .off)
        XCTAssertEqual(s.sharpen, 0)
        XCTAssertEqual(s.superResolution, .metalFXSpatial1440p)
        XCTAssertTrue(MetalEnhancementEngine.gradeIsNeutral(s, lutActive: false))
        XCTAssertEqual(s.textureDetail, 0); XCTAssertEqual(s.clarity, 0); XCTAssertEqual(s.dehaze, 0)
        XCTAssertEqual(s.audioVolume, 0.6, accuracy: 1e-6, "audio preference preserved")
        XCTAssertTrue(s.displaySync)

        // Current-schema files with missing keys decode with defaults instead of being discarded.
        let partial = #"{"schemaVersion":3,"sharpen":0.3,"superResolution":"MetalFX Spatial → 4K (2160p)","contrast":"bogus"}"#
        let p = try JSONDecoder().decode(EnhancementSettings.self, from: partial.data(using: .utf8)!).migrated()
        XCTAssertEqual(p.sharpen, 0.3, accuracy: 1e-6, "current schema keeps user choices")
        XCTAssertEqual(p.superResolution, .metalFXSpatial4K)
        XCTAssertEqual(p.contrast, 1.0, "bad value falls back to default")
        let nan = EnhancementSettings()
        var bad = nan; bad.exposure = .nan; bad.contrast = 9
        XCTAssertEqual(bad.sanitized().exposure, 0); XCTAssertEqual(bad.sanitized().contrast, 2)
    }

    func testNamedPresetsPersistIndependently() throws {
        let suite = "veyra-preset-tests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(VeyraViewModel.loadCustomPresets(from: defaults).isEmpty)

        var play = EnhancementSettings.defaultStartup
        play.lutPath = "/tmp/play.cube"
        play.aspectMode = .fillCrop
        let presets = ["Elgato Play": play, "Elgato Record": EnhancementSettings.passthrough]
        try VeyraViewModel.writeCustomPresets(presets, to: defaults)

        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(VeyraViewModel.loadCustomPresets(from: reopened), presets)
    }

    func testDefaultPresetIsPureUpscaler() {
        let d = EnhancementSettings.defaultStartup
        XCTAssertTrue(d.masterEnabled)
        XCTAssertEqual(d.frameGen, .off)
        XCTAssertFalse(d.deduplicate60To30)
        XCTAssertFalse(d.denoiseEnabled)
        XCTAssertEqual(d.fxaaQuality, .off)
        XCTAssertEqual(d.sharpen, 0)
        XCTAssertEqual(d.superResolution, .metalFXSpatial1440p)
        XCTAssertTrue(MetalEnhancementEngine.gradeIsNeutral(d, lutActive: false))
        XCTAssertEqual(MetalEnhancementEngine.autoScalerMode(grade: false, detail: false, fxaa: false, edrBoost: 0), .perceptual)
        // The opt-in Frame Gen preset is still intact.
        XCTAssertEqual(EnhancementSettings.gta6XboxSeriesS60fps.frameGen, .vtLowLatency2x)
        XCTAssertTrue(EnhancementSettings.gta6XboxSeriesS60fps.deduplicate60To30)
    }
}

// MARK: - GPU pipeline tests (Apple Silicon)

final class VeyraGPUTests: XCTestCase {
    var device: MTLDevice!

    override func setUpWithError() throws {
        guard let d = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal GPU available") }
        device = d
    }

    func testMetalEngineInitializesOnAppleSilicon() throws {
        let engine = MetalEnhancementEngine(device: device)
        XCTAssertNotNil(engine, "MetalEnhancementEngine must compile all Veyra Metal kernels")
        XCTAssertTrue(engine?.metalFXSupported == true, "Apple Silicon must support MetalFX")
    }

    private func stats(_ r: (pixels: [Float16], width: Int, height: Int, passes: Int, gamma: Bool)) -> (mean: SIMD3<Double>, bad: Int) {
        var sum = SIMD3<Double>(0, 0, 0)
        var bad = 0
        let n = r.width * r.height
        for i in 0..<n {
            let p = SIMD3<Double>(Double(Float(r.pixels[i * 4])), Double(Float(r.pixels[i * 4 + 1])), Double(Float(r.pixels[i * 4 + 2])))
            if !p.x.isFinite || !p.y.isFinite || !p.z.isFinite || p.min() < 0 { bad += 1; continue }
            sum += p
        }
        return (sum / Double(max(n - bad, 1)), bad)
    }

    /// Pure upscaler fast path: exactly 2 compute passes (NV12 convert + MetalFX), correct BT.709
    /// limited-range decode, no NaN/negative pixels.
    func testPureUpscalerFastPathPassCountAndColour() throws {
        let engine = try XCTUnwrap(MetalEnhancementEngine(device: device))
        // Y = 126 (limited range) -> gamma 0.5023 -> linear 0.2164
        let grey = makeNV12 { _, _ in 126 }
        let r = try XCTUnwrap(engine.debugRenderOffscreen(buffer: grey, settings: .pureUpscaler))
        XCTAssertEqual(r.passes, 2, "pure path must be NV12->RGB + MetalFX only")
        XCTAssertTrue(r.gamma, "pure path runs MetalFX in perceptual mode on gamma data")
        XCTAssertEqual(r.width, 2560); XCTAssertEqual(r.height, 1440)
        let s = stats(r)
        XCTAssertEqual(s.bad, 0)
        let expected = pow((126.0 / 255.0 - 16.0 / 255.0) * 255.0 / 219.0 + 0.055, 2.4) / pow(1.055, 2.4)
        XCTAssertEqual(s.mean.x, expected, accuracy: 0.004)
        XCTAssertEqual(s.mean.y, expected, accuracy: 0.004)
        XCTAssertEqual(s.mean.z, expected, accuracy: 0.004)
    }

    /// Flicker guard: a real frame and an interpolated frame with identical pixels must decode
    /// identically (same range/matrix), and re-rendering is bit-identical across working slots.
    func testRealAndInterpolatedFramesDecodeIdenticallyAcrossSlots() throws {
        let engine = try XCTUnwrap(MetalEnhancementEngine(device: device))
        let frame = movingFrame(7)
        for settings in [EnhancementSettings.pureUpscaler, .gta6XboxSeriesS60fps, .cinemaHDR] {
            let a = try XCTUnwrap(engine.debugRenderOffscreen(buffer: frame, settings: settings, isInterpolated: false, slot: 0))
            let b = try XCTUnwrap(engine.debugRenderOffscreen(buffer: frame, settings: settings, isInterpolated: true, slot: 1))
            let c = try XCTUnwrap(engine.debugRenderOffscreen(buffer: frame, settings: settings, isInterpolated: false, slot: 2))
            XCTAssertEqual(a.pixels, b.pixels, "real vs interpolated decode differs (brightness flicker)")
            XCTAssertEqual(a.pixels, c.pixels, "pipeline is not deterministic across slots")
            XCTAssertEqual(stats(a).bad, 0, "NaN/negative pixels")
        }
    }

    /// End-to-end: 60 Hz capture of 30 fps content through the real engine (dedup + VT ML frame gen +
    /// pacer + render thread). Presentation order must be strictly chronological.
    func testEndToEndFrameGenPresentsChronologically() throws {
        let engine = try XCTUnwrap(MetalEnhancementEngine(device: device))
        guard engine.vtFrameGenSupported else { throw XCTSkip("VT frame interpolation unsupported") }
        var settings = EnhancementSettings.gta6XboxSeriesS60fps
        settings.superResolution = .off
        engine.updateSettings(settings)
        engine.setSourceKind(.captureCard)
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.drawableSize = CGSize(width: 1280, height: 720)
        layer.maximumDrawableCount = 3
        engine.setDrawableSize(width: 1280, height: 720)

        let frames = (0..<16).map { movingFrame($0) }
        let lock = NSLock()
        var shown: [(UInt64, Bool)] = []
        engine.onPresentForTest = { seq, interp in lock.lock(); shown.append((seq, interp)); lock.unlock() }

        let renderQueue = DispatchQueue(label: "test.render", qos: .userInteractive)
        let start = CACurrentMediaTime()
        let duration = 3.0
        let renderDone = expectation(description: "render")
        renderQueue.async {
            var tick = 0
            while CACurrentMediaTime() - start < duration + 0.2 {
                let target = start + Double(tick) / 60.0
                while CACurrentMediaTime() < target { usleep(200) }
                autoreleasepool { engine.renderTick(layer: layer, targetTime: CACurrentMediaTime(), reason: .displayLink) }
                tick += 1
            }
            renderDone.fulfill()
        }
        // 60 Hz capture, each content frame repeated twice (Xbox 30 fps over 60 Hz HDMI).
        for i in 0..<Int(duration * 60) {
            let target = start + Double(i) / 60.0 + 0.004
            while CACurrentMediaTime() < target { usleep(200) }
            let pts = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 1_000_000)
            engine.submitIncomingFrame(frames[(i / 2) % frames.count], presentationTime: pts)
        }
        wait(for: [renderDone], timeout: duration + 5)
        lock.lock(); let seqs = shown; lock.unlock()

        XCTAssertGreaterThan(seqs.count, 60)
        var lastKey = -Double.infinity
        for (i, s) in seqs.enumerated() {
            let key = Double(s.0) - (s.1 ? 0.5 : 0)
            XCTAssertGreaterThan(key, lastKey, "out-of-order presentation at \(i): \(seqs[max(0, i - 3)...i])")
            lastKey = key
        }
        let interps = seqs.filter { $0.1 }.count
        let reals = seqs.count - interps
        print("[Veyra e2e] presented \(seqs.count) frames in \(duration)s: \(reals) real + \(interps) ML midframes")
        XCTAssertGreaterThan(reals, Int(duration * 25), "30 fps content must be ~30 unique fps after dedup (not 20)")
        XCTAssertGreaterThan(interps, Int(duration * 15), "frame generation must produce midframes")
    }

    // MARK: Benchmarks (printed into the test log)

    func testBenchmarkPipelinesOnThisGPU() throws {
        let engine = try XCTUnwrap(MetalEnhancementEngine(device: device))
        let frame = movingFrame(5)
        var configs: [(String, EnhancementSettings, MTLFXSpatialScalerColorProcessingMode?)] = []
        configs.append(("Pure Upscaler 1080p->1440p (perceptual, default)", .pureUpscaler, nil))
        configs.append(("Pure Upscaler 1080p->1440p (linear)", .pureUpscaler, .linear))
        configs.append(("Pure Upscaler 1080p->1440p (hdr)", .pureUpscaler, .hdr))
        var p4k = EnhancementSettings.pureUpscaler; p4k.superResolution = .metalFXSpatial4K
        configs.append(("Pure Upscaler 1080p->4K (perceptual)", p4k, nil))
        var native = EnhancementSettings.pureUpscaler; native.superResolution = .off
        configs.append(("Native 1080p passthrough", native, nil))
        configs.append(("GTA 6 Enhanced chain 1440p (old default filters)", .gta6XboxSeriesS60fps, nil))

        var report = "\n===== Veyra GPU benchmark on \(device.name) =====\n"
        var pureMs = 0.0
        for (name, s, mode) in configs {
            engine.scalerModeOverride = mode
            let r = try XCTUnwrap(engine.benchmark(buffer: frame, settings: s, iterations: 40, drawableW: 2560, drawableH: 1440))
            report += "\(name)  -> \(r.outputSize.0)x\(r.outputSize.1)\n\(r.summary)\n"
            if mode == nil && name.hasPrefix("Pure Upscaler 1080p->1440p") { pureMs = r.fusedTotalMs + r.presentMs }
        }
        engine.scalerModeOverride = nil
        if let fg = engine.benchmarkFrameGeneration(previous: movingFrame(1), current: movingFrame(2)) {
            report += String(format: "VTLowLatencyFrameInterpolation 1080p midframe: %.2f ms\n", fg)
        }
        print(report)
        XCTAssertLessThan(pureMs, 8.0, "pure upscaler path must fit well inside a 16.7 ms frame")
    }

    /// Objective MetalFX colour-mode comparison: render an analytic pattern at 1080p and 1440p (ground truth),
    /// upscale 1080p -> 1440p, and measure PSNR / mean brightness shift in display (gamma) space.
    func testMetalFXColourModeQuality() throws {
        guard MTLFXSpatialScalerDescriptor.supportsDevice(device) else { throw XCTSkip("MetalFX unsupported") }
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        inline float3 toLin(float3 c) { return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045); }
        inline float pat(float2 p) {            // p in 0..1, display-referred value 0..1
            float2 q = float2(p.x * 16.0 / 9.0, p.y);
            if (p.x < 0.34) {                   // rotated hard-edged stripes (edge quality)
                float a = 0.21; float u = q.x * cos(a) + q.y * sin(a);
                return fract(u * 22.0) < 0.5 ? 0.06 : 0.94;
            } else if (p.x < 0.67) {            // rings (detail / ringing)
                float r = length(q - float2(0.89, 0.5));
                return 0.5 + 0.42 * cos(r * r * 900.0);
            }
            float g = p.y;                      // smooth gradient (banding / brightness shift)
            float grid = (fract(q.x * 40.0) < 0.06 || fract(q.y * 24.0) < 0.06) ? 0.35 : 0.0;
            return saturate(g * 0.9 + 0.05 + grid);
        }
        kernel void render(texture2d<float, access::write> o [[texture(0)]], constant uint& linear [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
            float2 sz = float2(o.get_width(), o.get_height());
            if (gid.x >= uint(sz.x) || gid.y >= uint(sz.y)) return;
            float acc = 0;
            for (int j = 0; j < 4; ++j) for (int i = 0; i < 4; ++i)
                acc += pat((float2(gid) + (float2(i, j) + 0.5) / 4.0) / sz);
            float3 c = float3(acc / 16.0);
            o.write(float4(linear != 0 ? toLin(c) : c, 1.0), gid);
        }
        kernel void bilinear(texture2d<float, access::sample> i [[texture(0)]], texture2d<float, access::write> o [[texture(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float2 sz = float2(o.get_width(), o.get_height());
            if (gid.x >= uint(sz.x) || gid.y >= uint(sz.y)) return;
            o.write(i.sample(s, (float2(gid) + 0.5) / sz), gid);
        }
        """
        let lib = try device.makeLibrary(source: src, options: nil)
        let renderPSO = try device.makeComputePipelineState(function: lib.makeFunction(name: "render")!)
        let bilinearPSO = try device.makeComputePipelineState(function: lib.makeFunction(name: "bilinear")!)
        let queue = device.makeCommandQueue()!

        func tex(_ w: Int, _ h: Int, shared: Bool = false) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite, .renderTarget]
            d.storageMode = shared ? .shared : .private
            return device.makeTexture(descriptor: d)!
        }
        func run(_ pso: MTLComputePipelineState, _ textures: [MTLTexture], linear: UInt32 = 0) {
            let cb = queue.makeCommandBuffer()!
            let e = cb.makeComputeCommandEncoder()!
            e.setComputePipelineState(pso)
            for (i, t) in textures.enumerated() { e.setTexture(t, index: i) }
            var l = linear
            e.setBytes(&l, length: 4, index: 0)
            let o = textures.last!
            e.dispatchThreads(MTLSize(width: o.width, height: o.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        }
        func readGamma(_ t: MTLTexture, linear: Bool) -> [Double] {
            let staging = tex(t.width, t.height, shared: true)
            let cb = queue.makeCommandBuffer()!
            let b = cb.makeBlitCommandEncoder()!
            b.copy(from: t, to: staging); b.endEncoding(); cb.commit(); cb.waitUntilCompleted()
            var px = [Float16](repeating: 0, count: t.width * t.height * 4)
            staging.getBytes(&px, bytesPerRow: t.width * 8, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
            return stride(from: 0, to: px.count, by: 4).map {
                let v = max(Double(Float(px[$0 + 1])), 0)
                return linear ? (v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055) : v
            }
        }
        func metrics(_ a: [Double], _ b: [Double]) -> (psnr: Double, shift: Double) {
            var mse = 0.0, shift = 0.0
            for i in 0..<a.count { let d = a[i] - b[i]; mse += d * d; shift += d }
            mse /= Double(a.count)
            return (10 * log10(1 / max(mse, 1e-12)), shift / Double(a.count))
        }

        let truthTex = tex(2560, 1440)
        run(renderPSO, [truthTex], linear: 0)
        let truth = readGamma(truthTex, linear: false)

        var lines = "\n===== MetalFX Spatial colour-mode quality, 1080p -> 1440p vs analytic ground truth =====\n"
        var results: [String: (Double, Double, Double)] = [:]
        for (name, mode, linear) in [("perceptual (gamma in)", MTLFXSpatialScalerColorProcessingMode.perceptual, false),
                                     ("linear     (linear in)", .linear, true),
                                     ("hdr        (linear in)", .hdr, true)] {
            let input = tex(1920, 1080)
            run(renderPSO, [input], linear: linear ? 1 : 0)
            let desc = MTLFXSpatialScalerDescriptor()
            desc.inputWidth = 1920; desc.inputHeight = 1080; desc.outputWidth = 2560; desc.outputHeight = 1440
            desc.colorTextureFormat = .rgba16Float; desc.outputTextureFormat = .rgba16Float
            desc.colorProcessingMode = mode
            let scaler = try XCTUnwrap(desc.makeSpatialScaler(device: device))
            let out = tex(2560, 1440)
            var gpu = 0.0
            for i in 0..<25 {
                let cb = queue.makeCommandBuffer()!
                scaler.colorTexture = input; scaler.outputTexture = out
                scaler.inputContentWidth = 1920; scaler.inputContentHeight = 1080
                scaler.encode(commandBuffer: cb); cb.commit(); cb.waitUntilCompleted()
                if i >= 5 { gpu += (cb.gpuEndTime - cb.gpuStartTime) * 1000 }
            }
            let m = metrics(readGamma(out, linear: linear), truth)
            results[name] = (m.psnr, m.shift, gpu / 20)
            lines += String(format: "  MetalFX %@ PSNR %.2f dB  mean shift %+.4f  GPU %.3f ms\n", name as NSString, m.psnr, m.shift, gpu / 20)
        }
        let input = tex(1920, 1080)
        run(renderPSO, [input], linear: 0)
        let bil = tex(2560, 1440)
        run(bilinearPSO, [input, bil])
        let mb = metrics(readGamma(bil, linear: false), truth)
        lines += String(format: "  Bilinear baseline                PSNR %.2f dB  mean shift %+.4f\n", mb.psnr, mb.shift)
        print(lines)

        let perceptual = results["perceptual (gamma in)"]!
        XCTAssertLessThan(abs(perceptual.1), 0.01, "perceptual mode must not shift brightness")
        XCTAssertGreaterThan(perceptual.0, mb.psnr, "MetalFX must beat bilinear")
        for (name, r) in results where name != "perceptual (gamma in)" {
            XCTAssertGreaterThanOrEqual(perceptual.0 + 0.25, r.0, "perceptual should be at least as clean as \(name)")
        }
    }

    func testAspectModesAnd16By10MetalFX() throws {
        // Verify UV transforms for 1920x1080 (16:9) -> 2560x1600 (MacBook Air 16:10 Retina)
        let fit = MetalEnhancementEngine.presentUVTransform(srcW: 1920, srcH: 1080, dstW: 2560, dstH: 1600, mode: .fit)
        XCTAssertEqual(fit.scale.x, 1.0, accuracy: 1e-4)
        XCTAssertEqual(fit.scale.y, 0.9, accuracy: 1e-4) // 1440 / 1600
        XCTAssertEqual(fit.panoWarp, 0, accuracy: 1e-5)

        let crop = MetalEnhancementEngine.presentUVTransform(srcW: 1920, srcH: 1080, dstW: 2560, dstH: 1600, mode: .fillCrop)
        XCTAssertEqual(crop.scale.x, 16.0 / 9.0 / 1.6, accuracy: 1e-4) // 1.1111 (zero distortion)
        XCTAssertEqual(crop.scale.y, 1.0, accuracy: 1e-4)
        XCTAssertEqual(crop.panoWarp, 0, accuracy: 1e-5)

        let pano = MetalEnhancementEngine.presentUVTransform(srcW: 1920, srcH: 1080, dstW: 2560, dstH: 1600, mode: .panoramic)
        XCTAssertEqual(pano.scale.x, 1.0, accuracy: 1e-4)
        XCTAssertEqual(pano.scale.y, 1.0, accuracy: 1e-4)
        XCTAssertEqual(pano.panoWarp, 0.1, accuracy: 1e-4) // 1 - 0.90 -> exact 1:1 center

        let hybrid = MetalEnhancementEngine.presentUVTransform(srcW: 1920, srcH: 1080, dstW: 2560, dstH: 1600, mode: .smartHybrid)
        XCTAssertGreaterThan(hybrid.scale.x, 1.04)
        XCTAssertLessThan(hybrid.scale.x, 1.07)
        XCTAssertEqual(hybrid.scale.y, 1.0, accuracy: 1e-4)

        let stretch = MetalEnhancementEngine.presentUVTransform(srcW: 1920, srcH: 1080, dstW: 2560, dstH: 1600, mode: .stretch)
        XCTAssertEqual(stretch.scale.x, 1.0, accuracy: 1e-4)
        XCTAssertEqual(stretch.scale.y, 1.0, accuracy: 1e-4)
        XCTAssertEqual(stretch.panoWarp, 0, accuracy: 1e-5)

        // Verify MetalFX runs cleanly for all 16:10 Retina targets on Apple Silicon
        let engine = try XCTUnwrap(MetalEnhancementEngine(device: device))
        let frame = movingFrame(3)
        for mode in AspectMode.allCases {
            var s = EnhancementSettings.pureUpscaler
            s.aspectMode = mode
            let out = try XCTUnwrap(engine.debugRenderOffscreen(buffer: frame, settings: s, slot: 0))
            XCTAssertEqual(stats(out).bad, 0, "NaN/negative pixels for \(mode)")
            if mode == .fit {
                XCTAssertEqual(out.width, 2560); XCTAssertEqual(out.height, 1440)
            } else {
                XCTAssertEqual(out.height, 1600, "16:10 mode \(mode) should upscale directly to 1600p")
            }
        }
    }
}
