// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

public struct ContentView: View {
    @ObservedObject public var vm: VeyraViewModel
    @State private var selectedTab: InspectorTab = .picture
    @State private var showSavePreset = false
    @State private var presetName = ""

    enum InspectorTab: String, CaseIterable, Identifiable {
        case source = "Source"
        case picture = "Picture"
        case frameGen = "Frame Gen"
        case color = "Colour"
        case hardware = "M5 / OBS"
        var id: String { rawValue }
    }

    public init(vm: VeyraViewModel) {
        self.vm = vm
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !vm.cinemaMode {
                topBar
                Divider()
            }

            HStack(spacing: 0) {
                viewportArea
                if !vm.cinemaMode {
                    Divider()
                    inspectorPanel
                        .frame(width: 340)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 960, minHeight: 600)
        .alert("Save Current Preset", isPresented: $showSavePreset) {
            TextField("Preset name", text: $presetName)
            Button("Cancel", role: .cancel) {}
            Button("Save") { vm.saveCurrentPreset(named: presetName) }
                .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    // MARK: - Top Control Strip

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                if let iconURL = Bundle.main.url(forResource: "veyra-app-icon", withExtension: "png"),
                   let nsImg = NSImage(contentsOf: iconURL) {
                    Image(nsImage: nsImg)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 20, height: 20)
                } else {
                    Image(systemName: "sparkles.tv.fill")
                        .foregroundStyle(.yellow)
                }
                Text("Veyra")
                    .font(.headline.bold())
                Text("macOS")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.yellow.opacity(0.18), in: Capsule())
                    .foregroundStyle(.yellow)
            }

            Picker("Source", selection: Binding(
                get: { vm.sourceKind },
                set: { vm.switchSource($0) }
            )) {
                ForEach(SourceKind.allCases) { kind in
                    Text(kind.rawValue).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 310)

            Spacer()

            Menu("Presets") {
                Button("Pure Upscaler · Ultra-Low Latency (Default)") {
                    vm.applyPreset(.pureUpscaler, name: "Pure Upscaler · Ultra-Low Latency")
                }
                Button("GTA 6 · Enhanced (No FG)") {
                    vm.applyPreset(.gta6LowLatency, name: "GTA 6 · Enhanced")
                }
                Button("GTA 6 · 60fps ML Frame Gen (+1 frame latency)") {
                    vm.applyPreset(.gta6XboxSeriesS60fps, name: "GTA 6 · 60fps ML Frame Gen")
                }
                Button("Cinema · MetalFX 4K + EDR") {
                    vm.applyPreset(.cinemaHDR, name: "Cinema HDR")
                }
                Divider()
                Button("Original (Passthrough)") {
                    vm.applyPreset(.passthrough, name: "Original")
                }
                Divider()
                ForEach(vm.customPresets.keys.sorted(), id: \.self) { name in
                    Button(name) { vm.applyCustomPreset(named: name) }
                }
                Button("Save Current Preset…") {
                    presetName = ""
                    showSavePreset = true
                }
            }
            .frame(width: 100)

            Toggle(isOn: $vm.settings.masterEnabled) {
                Label(vm.settings.masterEnabled ? "Enhanced" : "Bypassed",
                      systemImage: vm.settings.masterEnabled ? "wand.and.stars" : "eye.slash")
            }
            .toggleStyle(.button)
            .tint(vm.settings.masterEnabled ? .yellow : .gray)

            Toggle(isOn: $vm.settings.splitCompare) {
                Label("Compare", systemImage: "rectangle.split.2x1")
            }
            .toggleStyle(.button)

            Button {
                vm.takeScreenshot()
            } label: {
                Image(systemName: "camera")
            }
            .help("Save Enhanced PNG Screenshot (S)")

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    vm.cinemaMode.toggle()
                }
            } label: {
                Image(systemName: vm.cinemaMode ? "sidebar.right" : "rectangle.expand.vertical")
            }
            .help("Toggle Cinema Mode (C)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Live Metal Viewport & Overlays

    private var viewportArea: some View {
        GeometryReader { geo in
            ZStack {
                MetalViewportView(engine: vm.engine, displaySync: vm.settings.displaySync)
                    .contentShape(Rectangle())
                    .onContinuousHover { _ in vm.pointerActivity() }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if vm.settings.splitCompare {
                                    let pos = Float(value.location.x / max(geo.size.width, 1))
                                    vm.settings.splitPosition = min(max(pos, 0.02), 0.98)
                                }
                            }
                    )

                // Split-screen labels
                if vm.settings.splitCompare && vm.settings.masterEnabled {
                    VStack {
                        HStack {
                            Text("ORIGINAL")
                                .font(.caption2.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.65), in: Capsule())
                            Spacer()
                            Text("VEYRA ENHANCED")
                                .font(.caption2.bold())
                                .foregroundStyle(.yellow)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.65), in: Capsule())
                        }
                        .padding(12)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }

                // Telemetry HUD (bottom-left) + cinema floating bar (bottom-right, auto-hides)
                VStack {
                    Spacer()
                    HStack(alignment: .bottom) {
                        if vm.settings.showTelemetryHUD {
                            telemetryOverlay
                        }
                        Spacer()
                        if vm.cinemaMode && !vm.settings.hideFloatingBarInCinema {
                            cinemaFloatingBar
                                .onHover { vm.floatingBarHovered($0) }
                                .opacity(vm.floatingBarVisible ? 1 : 0)
                                .allowsHitTesting(vm.floatingBarVisible)
                                .animation(.easeInOut(duration: 0.35), value: vm.floatingBarVisible)
                        }
                    }
                    .padding(12)
                }

                // Toast notification
                if let toast = vm.toastMessage {
                    VStack {
                        Text(toast)
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.top, 14)
                        Spacer()
                    }
                    .transition(.opacity)
                }
            }
        }
    }

    private var telemetryOverlay: some View {
        HStack(spacing: 12) {
            metric("IN", vm.telemetry.inputResolution)
            metric("OUT", vm.telemetry.outputResolution)
            metric("SRC FPS", String(format: "%.0f", vm.telemetry.captureFPS))
            if vm.settings.deduplicate60To30 {
                metric("CONTENT", String(format: "%.0f fps", vm.telemetry.uniqueContentFPS))
            }
            metric("DISP", String(format: "%.0f fps", vm.telemetry.presentedFPS))
            metric("GPU", String(format: "%.2f ms · %d", vm.telemetry.totalGpuMs, vm.telemetry.gpuPasses))
            metric("LAT→GLASS", vm.telemetry.latencyMs > 0 ? String(format: "%.1f ms", vm.telemetry.latencyMs) : "—")
            if vm.telemetry.captureToGlassMs > 0 {
                metric("CAP→GLASS", String(format: "%.1f ms", vm.telemetry.captureToGlassMs))
            }
            metric("SR", vm.telemetry.srBackend)
            metric("FG", vm.telemetry.fgStatus)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.12), lineWidth: 1))
        .allowsHitTesting(false)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
        }
    }

    private var cinemaFloatingBar: some View {
        HStack(spacing: 8) {
            Button(vm.settings.masterEnabled ? "Enhanced" : "Original") {
                vm.settings.masterEnabled.toggle()
            }
            Button(vm.settings.aspectMode.shortLabel) {
                vm.cycleAspectMode()
            }
            .help("Cycle 16:9 / 16:10 Screen Fill Mode (⌘⇧A)")
            Button(vm.settings.splitCompare ? "Split On" : "Split") {
                vm.settings.splitCompare.toggle()
            }
            Button(vm.settings.showTelemetryHUD ? "Hide HUD" : "Show HUD") {
                vm.toggleTelemetryHUD()
            }
            Button("Hide Bar") {
                vm.toggleFloatingBarHidden()
            }
            .help("Hide this bar in Cinema mode (⌘⇧H). ⌘⇧C brings all controls back.")
            Button("Show Controls") {
                withAnimation { vm.showAllControls() }
            }
        }
        .buttonStyle(.bordered)
        .padding(6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Professional Mode Inspector Panel

    private var inspectorPanel: some View {
        VStack(spacing: 0) {
            Picker("Tab", selection: $selectedTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .source: sourceTab
                    case .picture: pictureTab
                    case .frameGen: frameGenTab
                    case .color: colorTab
                    case .hardware: hardwareTab
                    }
                }
                .padding(12)
            }

            Divider()
            HStack {
                Circle()
                    .fill(vm.statusMessage.hasPrefix("Live") ? Color.green : Color.yellow)
                    .frame(width: 8, height: 8)
                Text(vm.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Toggle("HUD", isOn: $vm.settings.showTelemetryHUD)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Tab 1: Source & Audio

    private var sourceTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Capture Card (UVC)")
            HStack {
                Picker("Video Device", selection: Binding(
                    get: { vm.selectedVideoDeviceID },
                    set: { vm.selectVideoDevice($0) }
                )) {
                    ForEach(vm.videoDevices) { dev in
                        Text(dev.isExternalCaptureCard ? "🎮 \(dev.name)" : dev.name).tag(dev.id)
                    }
                }
                Button {
                    vm.refreshDevicesAndStart()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Rescan USB capture cards")
            }

            if !vm.availableFormats.isEmpty {
                Picker("Format", selection: Binding(
                    get: { vm.selectedFormatID },
                    set: { vm.selectFormat($0) }
                )) {
                    ForEach(vm.availableFormats) { fmt in
                        Text(fmt.label).tag(fmt.id)
                    }
                }
            }

            Picker("Signal Color", selection: $vm.settings.colorSpace) {
                ForEach(CaptureColorSpace.allCases) { cs in
                    Text(cs.label).tag(cs)
                }
            }
            Toggle("Full Range (0–255)", isOn: $vm.settings.fullRange)
            LabeledContent("Negotiated", value: vm.captureFormat)
            Toggle("Keep display awake during live preview", isOn: $vm.keepDisplayAwake)
                .toggleStyle(.checkbox)
                .help("Prevents idle display sleep while receiving live capture frames.")
            Toggle("Xbox 60→30 Cadence Dedup", isOn: $vm.settings.deduplicate60To30)
            Text("Only needed for Frame Gen: removes repeated frames from 30fps Xbox games sent over 60Hz HDMI. Off = every captured frame is shown immediately.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Divider()
            sectionHeader("Capture Audio Monitoring")
            Picker("Audio Input", selection: Binding(
                get: { vm.selectedAudioDeviceID },
                set: { vm.selectAudioDevice($0) }
            )) {
                ForEach(vm.audioDevices) { dev in
                    Text(dev.isCaptureCard ? "🔊 \(dev.name)" : dev.name).tag(dev.id)
                }
            }
            Toggle("Monitor Audio in Veyra", isOn: Binding(
                get: { vm.settings.audioMonitoringEnabled },
                set: { vm.setAudioMonitoring($0) }
            ))
            sliderRow("Volume", value: $vm.settings.audioVolume, range: 0...1, format: "%.0f%%", scale: 100)

            Divider()
            sectionHeader("Local Video File")
            Button("Open Video File (.mp4 / .mov)…") {
                vm.openVideoFilePanel()
            }
        }
    }

    // MARK: - Tab 2: Picture, Denoise, AA & Super Resolution

    private var pictureTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Super Resolution (Apple Silicon)")
            Picker("Upscaler", selection: $vm.settings.superResolution) {
                ForEach(SuperResolutionMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.menu)
            Text("Pure path: NV12 → one convert pass → MetalFX Spatial → present. 1440p maps 1:1 onto the 2560-wide Liquid Retina panel in fullscreen; windowed output uses Catmull-Rom bicubic scaling.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Toggle("Display Sync (VSync)", isOn: $vm.settings.displaySync)
            Text("On: tear-free, frame shown at the next 60 Hz refresh. Off: shown immediately (lowest latency, may tear).")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Divider()
            sectionHeader("Screen Fill / Aspect (16:10 Retina)")
            Picker("Aspect", selection: $vm.settings.aspectMode) {
                ForEach(AspectMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.menu)
            Text("MetalFX upscales directly to 1600p for 16:10 modes. Panoramic keeps the center 1:1 undistorted with 0% HUD crop; Fill Crop trims ~5% off left/right with zero distortion; ⌘⇧A cycles live in fullscreen.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Divider()
            sectionHeader("Anti-Aliasing (Veyra FXAA 3.11)")
            Picker("FXAA", selection: $vm.settings.fxaaQuality) {
                ForEach(FxaaQuality.allCases) { q in
                    Text(q.label).tag(q)
                }
            }

            Divider()
            sectionHeader("Video Denoise (Bilateral Mean)")
            Toggle("Enable Video Denoise", isOn: $vm.settings.denoiseEnabled)
            if vm.settings.denoiseEnabled {
                sliderRow("Luma Denoise", value: $vm.settings.denoiseLuma, range: 0...1)
                sliderRow("Chroma Denoise", value: $vm.settings.denoiseChroma, range: 0...1)
            }

            Divider()
            sectionHeader("Adaptive Sharpening (RCAS)")
            sliderRow("Sharpen", value: $vm.settings.sharpen, range: 0...1)
        }
    }

    // MARK: - Tab 3: Frame Generation & HUD Protection

    private var frameGenTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Apple ML Frame Generation (30→60fps)")
            Picker("Backend", selection: $vm.settings.frameGen) {
                ForEach(FrameGenMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.menu)

            Text("Uses macOS 26/27 VideoToolbox VTLowLatencyFrameInterpolation directly on 1080p NV12 capture frames (~10.8 ms on Apple M5). Pair with 'Xbox 60→30 Cadence Dedup' for 30fps GTA 6 on Series S.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Divider()
            sectionHeader("HUD Protection (Anti-Ghosting)")
            Toggle("Bottom-Left (GTA 6 Minimap / Health)", isOn: $vm.settings.hudProtectBottomLeft)
            Toggle("Top-Right (Wanted Stars / Ammo / Cash)", isOn: $vm.settings.hudProtectTopRight)
            Toggle("Bottom-Right (Prompts / Speedometer)", isOn: $vm.settings.hudProtectBottomRight)
            Toggle("Top-Left (Notifications / Tips)", isOn: $vm.settings.hudProtectTopLeft)

            Divider()
            sectionHeader("Live Cadence Telemetry")
            LabeledContent("Status", value: vm.telemetry.fgStatus)
            LabeledContent("Duplicates Skipped", value: "\(vm.telemetry.duplicateFramesSkipped)")
            LabeledContent("Scene Cuts Guarded", value: "\(vm.telemetry.sceneCutsDetected)")
        }
    }

    // MARK: - Tab 4: Colour, Detail & 3D LUT

    private var colorTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Basic Colour & Tone")
            sliderRow("Exposure (EV)", value: $vm.settings.exposure, range: -2...2)
            sliderRow("Contrast", value: $vm.settings.contrast, range: 0.5...2.0)
            sliderRow("Saturation", value: $vm.settings.saturation, range: 0...2.0)
            sliderRow("Vibrance", value: $vm.settings.vibrance, range: -1...1)
            sliderRow("Temperature", value: $vm.settings.temperature, range: -1...1)
            sliderRow("Tint", value: $vm.settings.tint, range: -1...1)
            sliderRow("Shadows", value: $vm.settings.shadows, range: -1...1)
            sliderRow("Highlights", value: $vm.settings.highlights, range: -1...1)

            Divider()
            sectionHeader("Veyra Detail & Atmosphere")
            sliderRow("Texture", value: $vm.settings.textureDetail, range: -1...1)
            sliderRow("Clarity", value: $vm.settings.clarity, range: -1...1)
            sliderRow("Dehaze", value: $vm.settings.dehaze, range: -1...1)
            sliderRow("Auto-HDR (Retina EDR)", value: $vm.settings.edrBoost, range: 0...1)

            Divider()
            sectionHeader("3D LUT (.cube, Tetrahedral)")
            HStack {
                Button("Load .cube LUT…") {
                    vm.openLutFilePanel()
                }
                if !vm.settings.lutPath.isEmpty {
                    Button("Clear") { vm.clearLut() }
                }
            }
            if !vm.settings.lutPath.isEmpty {
                Text(URL(fileURLWithPath: vm.settings.lutPath).lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                sliderRow("LUT Strength", value: $vm.settings.lutStrength, range: 0...1, format: "%.0f%%", scale: 100)
            }
            if let err = vm.lutError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - Tab 5: Apple Silicon M5 / Metal 4 / OBS Studio Integration

    private var hardwareTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Apple Silicon Runtime")
            LabeledContent("GPU", value: vm.telemetry.deviceName.isEmpty ? "Apple Silicon" : vm.telemetry.deviceName)
            LabeledContent("Metal 4 FX", value: vm.telemetry.metal4Supported ? "Supported ✅" : "Fallback Metal 3")
            LabeledContent("MetalFX Spatial", value: vm.telemetry.metalFXSupported ? "Supported ✅" : "Unavailable")
            LabeledContent("VT ML Frame Gen", value: vm.telemetry.vtFrameGenSupported ? "Supported ✅" : "Unavailable")
            LabeledContent("Display EDR Headroom", value: String(format: "%.2f×", vm.telemetry.edrHeadroom))

            Divider()
            sectionHeader("OBS Studio 33.x Integration")
            Text("Two ways to use Veyra with OBS Studio on macOS:\n1. Best latency + 60fps Frame Gen: Play directly inside Veyra.app (close OBS capture source or capture Veyra's window in OBS to record/stream).\n2. Inside OBS Studio: Add the 'Veyra Enhancement' filter installed at ~/Library/Application Support/obs-studio/plugins/veyra-filter.plugin to your 'Xbox Capture Card' source!")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
            sectionHeader("Metal HUD & GPTK Tips")
            Text("Launch with MTL_HUD_ENABLED=1 to show Apple's native Metal Performance HUD overlay alongside Veyra.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
    }

    private func sliderRow(
        _ label: String,
        value: Binding<Float>,
        range: ClosedRange<Float>,
        format: String = "%.2f",
        scale: Float = 1.0
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.caption)
                Spacer()
                Text(String(format: format, value.wrappedValue * scale))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .controlSize(.small)
        }
    }
}
