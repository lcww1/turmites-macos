import SwiftUI

/// The floating transport bar — SPEC.md §6.3: ⏮ reset · ⏪ step-back ·
/// ⏸/▶ · ⏩ step · ×10ᵏ multipliers · jump-to-step · log speed slider ·
/// live actual steps/s · monospaced step counter. Run-to-next-event arrives
/// with the detectors in M4.
///
/// Adaptive: when the detail area narrows (inspector open, small window),
/// the bar drops to a tighter tier instead of overflowing under other
/// chrome. Every tier keeps a Stop/Cancel for a headless operation in
/// flight (a jump, a search, a big manual step), so no layout can strand
/// one (review F142/F298).
///
/// Every transport symbol sits in a fixed 18 pt frame (play/pause 22×18),
/// the Jump/Cancel label in a fixed slot, and the narrower tiers keep their
/// Cancel/Stop control in place greyed out when idle: no transport state
/// may change a tier's height OR its ideal width — the bar visibly jumped
/// when the flag became a stop control (review §1.2), and a state-dependent
/// width would let ViewThatFits drop a tier mid-jump (post-batch review).
struct TransportBar: View {
    @Bindable var session: LabSession

    /// Clicking a detent while Max is ticked adopts that detent and leaves
    /// Max (author request) — the slider stays interactive, dimmed instead
    /// of disabled so the Max state still reads.
    private var speedBinding: Binding<Double> {
        Binding(
            get: { session.speedExponent },
            set: { value in
                if session.maxSpeed { session.maxSpeed = false }
                session.speedExponent = value
            })
    }

    private static let multipliers = [1, 10, 100, 1_000, 10_000, 100_000]
    /// One slot for both "Jump" and "Cancel", so the swap cannot change the
    /// full tier's ideal width.
    private static let jumpLabelWidth: CGFloat = 48

    var body: some View {
        ViewThatFits(in: .horizontal) {
            chrome { fullContent }
            chrome { mediumContent }
            chrome { compactContent }
        }
        .padding(.horizontal, 16)
    }

    private func chrome(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .imageScale(.large)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .fixedSize()
            .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.separator, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
    }

    private var fullContent: some View {
        HStack(spacing: 14) {
            transportCore

            runToEventButton

            Divider().frame(height: 18)

            HStack(spacing: 6) {
                TextField("Step…", text: $session.jumpTargetText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 96)
                    .onSubmit { session.jump() }
                if session.jumpInProgress {
                    Button {
                        session.cancelJump()
                    } label: {
                        Text("Cancel").frame(width: Self.jumpLabelWidth)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        session.jump()
                    } label: {
                        Text("Jump").frame(width: Self.jumpLabelWidth)
                    }
                    .buttonStyle(.bordered)
                    // The same reading as jump() (review F128).
                    .disabled(session.parsedJumpTarget == nil)
                }
            }
            .help("Jump to an absolute step (headless, cancellable)")

            Divider().frame(height: 18)

            HStack(spacing: 8) {
                // The end labels sit OUTSIDE the slider: a slider's own
                // value labels dimmed unreadably when Max disabled it
                // (author report); the slider itself now stays interactive
                // at Max — clicking a detent adopts it and leaves Max.
                Text("1")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.primary)
                Slider(value: speedBinding, in: 0...8, step: 1) {
                    EmptyView()
                }
                .frame(width: 120)
                .opacity(session.maxSpeed ? 0.5 : 1)
                .accessibilityLabel("Speed target (log scale)")
                .accessibilityValue(Self.formatRate(pow(10, session.speedExponent)))
                .help(
                    "Speed target: \(Self.formatRate(pow(10, session.speedExponent))) — decade detents, 1…10⁸ steps/s; tick Max for unthrottled, or click a detent to leave Max"
                )
                Text("10⁸")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.primary)
                Toggle("Max", isOn: $session.maxSpeed)
                    .toggleStyle(.checkbox)
                    .fixedSize()
                    .help("Unthrottled")
                rateLabel
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(width: 124, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(rateHelp)
            }

            Divider().frame(height: 18)

            counterText
        }
    }

    /// The §6.3 core, shared by every tier: ⏮ · ⏪ · ⏸/▶ · ⏩ · ×10ᵏ.
    /// Enable conditions come from the session (shared with the Simulation
    /// menu): ⏪/▶/⏩ wait while a jump or a search is in flight — the
    /// Stop/Cancel control is the affordance in those modes (review §1.3).
    private var transportCore: some View {
        HStack(spacing: 6) {
            Button {
                session.reset()
            } label: {
                Image(systemName: "backward.end.alt")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            // A world build in flight is transport-busy like the other
            // buttons: a repeated ⏮ used to stack builds (post-batch review).
            .disabled(session.rebuildInProgress || session.strokeInProgress)
            .accessibilityLabel("Reset to step 0")
            .help(session.rebuildInProgress ? "Building the world…" : "Reset to step 0")

            Button {
                session.stepBackward()
            } label: {
                Image(systemName: "backward.frame")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .buttonRepeatBehavior(.enabled)
            .disabled(!session.canStepBack)
            .accessibilityLabel("Step backward")
            .help(session.stepBackHelp)

            Button {
                session.playPause()
            } label: {
                Image(systemName: session.isRunning ? "pause.fill" : "play.fill")
                    .frame(width: 22, height: 18)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.space, modifiers: [])
            .disabled(!session.canPlayPause)
            .accessibilityLabel(session.isRunning ? "Pause" : "Run")
            .help(playHelp)

            Button {
                session.stepForward()
            } label: {
                Image(systemName: "forward.frame")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .buttonRepeatBehavior(.enabled)
            .disabled(!session.canStepForward)
            .accessibilityLabel("Step forward")
            .help("Step forward (hold to repeat)")

            Picker("Step multiplier", selection: $session.stepMultiplier) {
                ForEach(Self.multipliers, id: \.self) { m in
                    Text("×\(m.formatted())").tag(m)
                }
            }
            .labelsHidden()
            .fixedSize()
            .help("Steps per ⏪/⏩ press")
        }
        .controlSize(.large)
    }

    private var playHelp: LocalizedStringKey {
        if session.isDead { return "The simulation has halted (no live heads)" }
        if session.runToEventInProgress { return "Searching for the next event — stop the search first" }
        if session.jumpInProgress { return "A jump is in flight — cancel it first" }
        return "Run / pause"
    }

    /// §6.3's "Run to next event": headless at Max until a detector event
    /// fires — the fastest way to find a highway or catch a symmetry. One
    /// button whose label and action follow the session (not an if/else
    /// swap): the control keeps its identity and its height when a search
    /// starts (review §1.2).
    private var runToEventButton: some View {
        let searching = session.runToEventInProgress
        return Button {
            if searching {
                session.cancelRunToEvent()
            } else {
                session.runToNextEvent()
            }
        } label: {
            Image(systemName: searching ? "stop.circle.fill" : "flag.checkered")
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.bordered)
        .tint(searching ? Color.red : nil)
        .controlSize(.large)
        .disabled(!searching && !session.canRunToEvent)
        .accessibilityLabel(searching ? "Stop run to event" : "Run to next event")
        .help(runToEventHelp)
    }

    private var runToEventHelp: LocalizedStringKey {
        if session.runToEventInProgress { return "Stop searching for the next event" }
        if session.jumpInProgress { return "A jump is in flight — cancel it first" }
        if !session.detectorsEnabled && !session.comparisonActive {
            return "Run to next event needs detectors — enable them in the Measure tab"
        }
        return "Run to the next event (highway, symmetry, halt) at Max speed"
    }

    /// Stop/Cancel for the tier that drops the jump button: whichever
    /// headless operation is in flight, one control ends it. Always in
    /// place — greyed out when idle (the visible-but-disabled macOS idiom
    /// the top bar's pills use) — so its tier's width never depends on the
    /// transport state.
    private var headlessStopButton: some View {
        let active = session.headlessInProgress
        return Button {
            session.cancelHeadless()
        } label: {
            Image(systemName: "stop.circle.fill")
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.bordered)
        .tint(active ? Color.red : nil)
        .controlSize(.large)
        .disabled(!active)
        .accessibilityLabel(session.runToEventInProgress ? "Stop run to event" : "Cancel jump")
        .help(
            active
                ? (session.runToEventInProgress ? "Stop searching for the next event" : "Cancel the jump")
                : "Stops a jump or a search while one is under way")
    }

    /// Narrow tier: transport, a slim jump field with its Cancel (greyed
    /// unless a jump is in flight — the slot never moves), the bare slider,
    /// counter.
    private var mediumContent: some View {
        HStack(spacing: 10) {
            transportCore
            runToEventButton
            Divider().frame(height: 18)
            TextField("Step…", text: $session.jumpTargetText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 76)
                .onSubmit { session.jump() }
            Button {
                session.cancelJump()
            } label: {
                Text("Cancel").frame(width: Self.jumpLabelWidth)
            }
            .buttonStyle(.bordered)
            .disabled(!session.jumpInProgress)
            .help(session.jumpInProgress ? "Cancel the jump" : "Cancels a jump while one is under way")
            Divider().frame(height: 18)
            Slider(value: speedBinding, in: 0...8, step: 1)
                .frame(width: 90)
                .opacity(session.maxSpeed ? 0.5 : 1)
                .accessibilityLabel("Speed target (log scale)")
                .accessibilityValue(Self.formatRate(pow(10, session.speedExponent)))
                .help(
                    "Speed target: \(Self.formatRate(pow(10, session.speedExponent))) — decade detents; tick Max for unthrottled, or click a detent to leave Max"
                )
            Toggle("Max", isOn: $session.maxSpeed)
                .toggleStyle(.checkbox)
                .fixedSize()
            counterText
        }
    }

    /// Minimal tier: transport, the stop control for anything headless, and
    /// the step counter.
    private var compactContent: some View {
        HStack(spacing: 10) {
            transportCore
            headlessStopButton
            Divider().frame(height: 18)
            counterText
        }
    }

    private var counterText: some View {
        Text(session.stepCount.formatted())
            .font(.body.monospacedDigit().weight(.medium))
            .frame(minWidth: 90, alignment: .trailing)
            .fixedSize(horizontal: true, vertical: false)
            .help("Step counter")
    }

    /// The live rate, named by what is producing it (review §1.1: a search
    /// or a jump used to read "paused" while the counter climbed). Built as
    /// `Text` literals so the words go through the String Catalog (§7.10).
    private var rateLabel: Text {
        let rate = session.displayedStepsPerSecond
        switch session.transportMode {
        case .searching:
            return rate > 0 ? Text("search \(Self.formatRate(rate))") : Text("search …")
        case .jumping:
            return rate > 0 ? Text("jump \(Self.formatRate(rate))") : Text("jump …")
        case .running:
            return rate > 0 ? Text(verbatim: Self.formatRate(rate)) : Text("…")
        case .idle:
            // Paused and throttled: show the set target so the slider
            // position always reads as a number.
            if !session.maxSpeed {
                return Text("@ \(Self.formatRate(pow(10, session.speedExponent)))")
            }
            return Text("paused")
        }
    }

    private var rateHelp: LocalizedStringKey {
        switch session.transportMode {
        case .searching: "Measured rate of the run-to-event search"
        case .jumping: "Measured rate of the jump"
        case .running: "Measured rate (the target is the slider's detent)"
        case .idle: session.maxSpeed ? "Paused (Max when running)" : "Paused — the target rate when running"
        }
    }

    static func formatRate(_ rate: Double) -> String {
        switch rate {
        case ..<1e3: String(format: "%.0f st/s", rate)
        case ..<1e6: String(format: "%.1fk st/s", rate / 1e3)
        default: String(format: "%.1fM st/s", rate / 1e6)
        }
    }
}
