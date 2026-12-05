import AppKit
import AulaCore
import SwiftUI

/// Guitar Mode: pick the guitar input, watch the meters, remove Mac audio
/// that the interface loops back, and light up the keyboard on strums.
struct GuitarView: View {
    @EnvironmentObject private var model: AppViewModel
    @EnvironmentObject private var guitar: GuitarController

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let error = guitar.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                // Same height side by side, so the top row lines up.
                ResponsiveColumns {
                    inputCard
                    lightsCard
                }
                .groupBoxStyle(CardGroupBoxStyle(fillsHeight: true))
                .fixedSize(horizontal: false, vertical: true)
                liveCard
                ResponsiveColumns {
                    VStack(alignment: .leading, spacing: 16) {
                        macAudioCard
                        shortcutCard
                    }
                    strengthCard
                }
            }
            .pageColumn()
        }
        .scrollBounceBehavior(.basedOnSize)
        .onAppear { guitar.refreshDevices() }
    }

    // MARK: - Input

    private var inputCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                CardRow(title: L10n.text("Guitar input"),
                        detail: L10n.text("Your audio interface might show up as \"USB-Audio\".")) {
                    Picker(L10n.text("Guitar input"), selection: $guitar.selectedDeviceUID) {
                        if guitar.selectedDeviceUID == nil {
                            Text(L10n.text("Choose…")).tag(String?.none)
                        }
                        ForEach(guitar.devices) { device in
                            Text(device.name).tag(String?.some(device.id))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Divider()
                HStack {
                    statusLine
                    Spacer()
                    Button {
                        guitar.toggleListening()
                    } label: {
                        Label(guitar.isListening ? L10n.text("Stop Listening") : L10n.text("Start Listening"),
                              systemImage: guitar.isListening ? "stop.fill" : "waveform")
                    }
                    .disabled(guitar.isStarting || guitar.selectedDeviceUID == nil)
                }
                .padding(.top, 4)
            }
        } label: {
            Label(L10n.text("Input"), systemImage: "cable.connector")
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        if guitar.isStarting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L10n.text("Starting…"))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if guitar.isListening {
            Label(guitar.isAudioFlowing
                  ? L10n.format("Listening · %d Hz", Int(guitar.sampleRate))
                  : L10n.text("No audio from this input"),
                  systemImage: guitar.isAudioFlowing ? "circle.fill" : "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(guitar.isAudioFlowing ? .green : .orange)
        } else {
            CardFootnote(L10n.text("Not listening."))
        }
    }

    // MARK: - Lights

    private var lightsCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 14) {
                    KeyboardGlow(color: guitar.color, scale: guitar.followScale, active: guitar.lightsOn)
                        .frame(width: 120, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(guitar.lightsOn ? L10n.text("Guitar Mode is on") : L10n.text("Guitar Mode is off"))
                            .font(.headline)
                        Text(L10n.format("%d light commands · %d replaced · %d failed",
                                         guitar.lightStats.sent, guitar.lightStats.replaced, guitar.lightStats.failed))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle(L10n.text("Guitar Mode"), isOn: Binding(
                        get: { guitar.lightsOn },
                        set: { $0 ? guitar.startLights() : guitar.stopLights(reason: nil) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!model.isDonglePresent && !guitar.lightsOn)
                }
                Divider()
                CardRow(title: L10n.text("Colour")) {
                    RGBColorEditor(color: $guitar.color)
                }
                if !model.isDonglePresent {
                    CardFootnote(L10n.text("Plug in the 2.4G receiver to light up the keyboard. The meters work without it."))
                        .foregroundStyle(.orange)
                } else {
                    CardFootnote(L10n.format("The keyboard glows while you play and fades with the sound. It stays awake while on, and turning off restores %@. Turns off after 5 minutes without playing.", restoreDescription))
                }
                if let error = guitar.lightStats.lastError, guitar.lightStats.failed > 0 {
                    CardFootnote(L10n.format("Last error: %@", error))
                        .foregroundStyle(.orange)
                }
            }
        } label: {
            Label(L10n.text("Keyboard lights"), systemImage: "light.max")
        }
    }

    /// What turning Guitar Mode off puts back, in words.
    private var restoreDescription: String {
        let lighting = model.lightingToRestore
        let colour = lighting.colorful
            ? L10n.text("rainbow")
            : String(format: "RGB %d, %d, %d", lighting.red, lighting.green, lighting.blue)
        return L10n.format("%@ (%@)", WirelessAulaLabels.rgbModeTitle(lighting.mode), colour)
    }

    // MARK: - Shortcut

    private var shortcutCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                CardRow(title: L10n.text("Fn+G turns Guitar Mode on and off"),
                        detail: L10n.text("From any app while this app runs (Launch at Login keeps it ready). ⌃⌥⌘G works too, without setup.")) {
                    Toggle(L10n.text("Keyboard shortcut"), isOn: $guitar.shortcutEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                if guitar.shortcutEnabled {
                    Divider()
                    HStack(alignment: .center, spacing: 12) {
                        if guitar.isFnGSetUp {
                            Label(L10n.text("Fn+G is set up on the keyboard."), systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            CardFootnote(L10n.text("One-time setup: connect the keyboard with the USB-C cable, then set up Fn+G. It makes Fn+G send F18, which the app listens for."))
                        }
                        Spacer(minLength: 8)
                        Button(guitar.isFnGSetUp ? L10n.text("Set Up Again") : L10n.text("Set Up Fn+G")) {
                            guitar.setUpFnG()
                        }
                        .disabled(model.isWorking)
                    }
                    if let status = model.keymapStatus {
                        CardFootnote(status)
                    }
                }
            }
        } label: {
            Label(L10n.text("Shortcut"), systemImage: "keyboard")
        }
    }

    // MARK: - Live

    private var liveCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        LevelMeter(title: guitar.capturesMacAudio ? L10n.text("Guitar (Mac audio removed)") : L10n.text("Guitar"),
                                   level: guitar.cleanedLevel, marker: guitar.minimumStrength, tint: .accentColor)
                        if guitar.capturesMacAudio {
                            LevelMeter(title: L10n.text("Pedal input (guitar + loopback)"),
                                       level: guitar.inputLevel, marker: nil, tint: .secondary)
                            LevelMeter(title: L10n.text("Mac audio"), level: guitar.macLevel ?? AudioLevel.silence,
                                       marker: nil, tint: .purple)
                        }
                    }
                    StrumIndicator(strum: guitar.lastStrum)
                        .frame(width: 92)
                }
                StrumHistoryGraph(history: guitar.history, strums: guitar.strums, now: guitar.audioTime,
                                  minimumStrength: guitar.minimumStrength, hardLevel: guitar.learnedHardLevel)
                    .frame(height: 150)
                HStack(spacing: 16) {
                    legend(color: .accentColor, text: L10n.text("Strum → brightness"))
                    legend(color: .secondary, text: L10n.text("Merged into the strum before"))
                    legend(color: .orange, text: L10n.text("Ignored (calibrating / finding Mac audio)"))
                    Spacer()
                    Text(L10n.format("%d strums", guitar.strumCount))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .opacity(guitar.isListening ? 1 : 0.45)
        } label: {
            Label(L10n.text("Live"), systemImage: "waveform.path.ecg")
        }
    }

    private func legend(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    // MARK: - Mac audio

    private var macAudioCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                CardRow(title: L10n.text("Ignore Mac audio"),
                        detail: L10n.text("For pedals with loopback on: removes the backing track from the guitar input, so only your playing lights the keyboard.")) {
                    Toggle(L10n.text("Ignore Mac audio"), isOn: $guitar.ignoreMacAudio)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                if guitar.ignoreMacAudio {
                    Divider()
                    cancelStatusView
                    HStack {
                        if guitar.hasSavedCalibration {
                            Button(L10n.text("Forget Calibration")) { guitar.forgetCalibration() }
                        }
                        Spacer()
                        Button {
                            guitar.calibrate()
                        } label: {
                            Label(L10n.format("Calibrate (%d s)", Int(GuitarController.calibrationSeconds)), systemImage: "tuningfork")
                        }
                        .disabled(!canCalibrate)
                    }
                    CardFootnote(L10n.text("To calibrate: start your backing track, mute the strings with your hand, press Calibrate and stay silent until it finishes. It's saved for this input, so you only need it once."))
                }
            }
        } label: {
            Label(L10n.text("Mac audio"), systemImage: "speaker.wave.2")
        }
    }

    private var canCalibrate: Bool {
        guard guitar.isListening, guitar.capturesMacAudio, let status = guitar.cancelStatus else { return false }
        return status.delay != nil && !status.isCalibrating
    }

    @ViewBuilder
    private var cancelStatusView: some View {
        if !guitar.isListening {
            CardFootnote(L10n.text("Start listening to remove Mac audio."))
        } else if let status = guitar.cancelStatus {
            if status.isCalibrating {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("Calibrating… keep the strings quiet."))
                        .font(.callout.weight(.semibold))
                    ProgressView(value: status.calibrationProgress)
                }
            } else if let delay = status.delay {
                VStack(alignment: .leading, spacing: 2) {
                    Label(status.isCalibrated ? L10n.text("Removing Mac audio (calibrated)") : L10n.text("Removing Mac audio (not calibrated yet)"),
                          systemImage: status.isCalibrated ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(status.isCalibrated ? .green : .orange)
                        .font(.callout)
                    // Without recent Mac audio the delay is only a guess
                    // (it is found again when the music resumes).
                    if (status.secondsSinceMeasured ?? 0) > 3 {
                        Text(L10n.text("Mac audio paused: the delay is checked again when it plays."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L10n.format("Loopback delay %.1f ms, drifting %.1f samples/s", delay / max(guitar.sampleRate, 1) * 1000, status.drift))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } else if (guitar.macLevel ?? AudioLevel.silence) > -70 {
                Label(L10n.text("Finding the Mac audio in the guitar input…"), systemImage: "magnifyingglass")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Label(L10n.text("Waiting for Mac audio. Play your backing track."), systemImage: "music.note")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Strength

    private var strengthCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                CardRow(title: L10n.text("Minimum strength"),
                        detail: L10n.text("Quieter sounds are ignored. Dashed line on the graph.")) {
                    HStack {
                        Slider(value: $guitar.minimumStrength, in: -60...(-25), step: 1)
                            .frame(width: 160)
                        Text(L10n.format("%d dB", Int(guitar.minimumStrength)))
                            .font(.caption.monospacedDigit())
                            .frame(width: 48, alignment: .trailing)
                    }
                }
                Divider()
                CardRow(title: L10n.text("Strum sensitivity"),
                        detail: L10n.text("How big a jump counts as a new strum on the graph and for learning hard strums. Lower catches strums over a ringing chord.")) {
                    HStack {
                        Slider(value: $guitar.strumJump, in: 3...12, step: 0.5)
                            .frame(width: 160)
                        Text(L10n.format("%.1f dB", guitar.strumJump))
                            .font(.caption.monospacedDigit())
                            .frame(width: 48, alignment: .trailing)
                    }
                }
                CardRow(title: L10n.text("Merge hits closer than"),
                        detail: L10n.text("Hits this close count as one strum (grey dots on the graph).")) {
                    HStack {
                        Slider(value: $guitar.mergeWindow, in: 0.08...0.4, step: 0.01)
                            .frame(width: 160)
                        Text(L10n.format("%d ms", Int((guitar.mergeWindow * 1000).rounded())))
                            .font(.caption.monospacedDigit())
                            .frame(width: 48, alignment: .trailing)
                    }
                }
                Divider()
                CardRow(title: L10n.text("Learn hard strums from my playing"),
                        detail: L10n.format("Brightness 5 is reached at %.0f dB now.", guitar.learnedHardLevel)) {
                    Toggle(L10n.text("Learn hard strums from my playing"), isOn: $guitar.learnsHardLevel)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                if guitar.learnsHardLevel {
                    HStack {
                        CardFootnote(L10n.text("Switching between clean and distorted patches? Reset so it relearns."))
                        Spacer()
                        Button(L10n.text("Reset")) { guitar.resetLearning() }
                    }
                } else {
                    CardRow(title: L10n.text("Hard strum level")) {
                        HStack {
                            Slider(value: $guitar.hardLevel, in: -35...(-3), step: 1)
                                .frame(width: 160)
                            Text(L10n.format("%d dB", Int(guitar.hardLevel)))
                                .font(.caption.monospacedDigit())
                                .frame(width: 48, alignment: .trailing)
                        }
                    }
                }
            }
        } label: {
            Label(L10n.text("Strum strength"), systemImage: "dial.medium")
        }
    }
}

// MARK: - Pieces

/// A horizontal level bar from −70 dB to 0 dB, with an optional marker line.
private struct LevelMeter: View {
    let title: String
    let level: Float
    let marker: Float?
    let tint: Color

    nonisolated private static let floor: Float = -70

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(level <= AudioLevel.silence + 1 ? "–" : L10n.format("%.0f dB", level))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(.quaternary)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(tint.gradient)
                        .frame(width: proxy.size.width * fraction(level))
                        .animation(.linear(duration: 0.05), value: level)
                    if let marker {
                        Rectangle()
                            .fill(Color.primary.opacity(0.6))
                            .frame(width: 1.5)
                            .offset(x: proxy.size.width * fraction(marker))
                    }
                }
            }
            .frame(height: 8)
        }
    }

    private func fraction(_ value: Float) -> CGFloat {
        CGFloat(min(max((value - Self.floor) / -Self.floor, 0), 1))
    }
}

/// Flashes on each strum, sized by how hard it was.
private struct StrumIndicator: View {
    let strum: GuitarController.StrumMark?

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            let age = strum.map { context.date.timeIntervalSince($0.date) } ?? 10
            let glow = max(0, 1 - age / 0.6)
            let size = 28 + CGFloat(strum?.brightness ?? 1) * 10
            VStack(spacing: 4) {
                ZStack {
                    Circle().fill(.quaternary).frame(width: 78, height: 78)
                    Circle()
                        .fill(color.opacity(0.25 + 0.75 * glow))
                        .frame(width: size, height: size)
                        .scaleEffect(1 + 0.15 * glow)
                }
                Text(caption)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(L10n.text("Last strum"))
        .accessibilityValue(caption)
    }

    private var color: Color {
        guard let strum else { return .secondary }
        if strum.ignored { return .orange }
        return strum.brightness == nil ? .secondary : .accentColor
    }

    private var caption: String {
        guard let strum else { return L10n.text("No strums yet") }
        if let brightness = strum.brightness {
            return L10n.format("%.0f dB → %d", strum.loudness, brightness)
        }
        return L10n.format("%.0f dB", strum.loudness)
    }
}

/// The last few seconds of guitar level, with a mark at each strum.
private struct StrumHistoryGraph: View {
    let history: [GuitarController.LevelPoint]
    let strums: [GuitarController.StrumMark]
    let now: Double
    let minimumStrength: Float
    let hardLevel: Float

    nonisolated private static let floor: Float = -70

    var body: some View {
        Canvas { context, size in
            let start = now - GuitarController.historySeconds
            func x(_ time: Double) -> CGFloat { CGFloat((time - start) / GuitarController.historySeconds) * size.width }
            func y(_ level: Float) -> CGFloat {
                size.height * (1 - CGFloat(min(max((level - Self.floor) / -Self.floor, 0), 1)))
            }

            context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6), with: .color(.primary.opacity(0.04)))

            for (level, opacity) in [(minimumStrength, 0.55), (hardLevel, 0.3)] {
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y(level)))
                line.addLine(to: CGPoint(x: size.width, y: y(level)))
                context.stroke(line, with: .color(.primary.opacity(opacity)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            }

            var curve = Path()
            for (index, point) in history.enumerated() {
                let position = CGPoint(x: x(point.time), y: y(point.level))
                index == 0 ? curve.move(to: position) : curve.addLine(to: position)
            }
            context.stroke(curve, with: .color(.accentColor.opacity(0.8)), lineWidth: 1.5)

            for strum in strums where strum.time >= start {
                let color: Color = strum.ignored ? .orange : (strum.brightness == nil ? .secondary : .accentColor)
                let point = CGPoint(x: x(strum.time), y: y(strum.loudness))
                var tick = Path()
                tick.move(to: CGPoint(x: point.x, y: size.height))
                tick.addLine(to: point)
                context.stroke(tick, with: .color(color.opacity(0.35)), lineWidth: 1)
                let radius: CGFloat = 3 + CGFloat(strum.brightness ?? 0)
                context.fill(Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)),
                             with: .color(color))
                if let brightness = strum.brightness {
                    context.draw(Text("\(brightness)").font(.caption2.bold()).foregroundStyle(color),
                                 at: CGPoint(x: point.x, y: max(point.y - radius - 8, 8)))
                }
            }
        }
        .accessibilityLabel(L10n.text("Guitar level over the last few seconds, with strums marked"))
    }
}

/// A stand-in keyboard showing the colour and brightness sent to the real one.
private struct KeyboardGlow: View {
    let color: Color
    /// Share of full colour (0 = dark).
    let scale: Double
    let active: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(color.opacity(0.08 + 0.85 * scale))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.15))
            }
            .overlay {
                // Key rows, for the look.
                VStack(spacing: 3) {
                    ForEach(0..<4, id: \.self) { _ in
                        HStack(spacing: 3) {
                            ForEach(0..<12, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 1.5).fill(Color.black.opacity(0.25))
                            }
                        }
                    }
                }
                .padding(6)
            }
            .shadow(color: color.opacity(0.6 * scale), radius: 10 * scale)
            .animation(.linear(duration: 0.08), value: scale)
            .opacity(active ? 1 : 0.6)
            .accessibilityHidden(true)
    }
}
