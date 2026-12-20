import simd
import AppKit
import SwiftUI
import TurmiteCore

/// The preview uses a bounded snapshot of the substrate at sheet opening.
/// Editing the palette never pauses, rewinds or copies the live simulation.
struct SymbolColourEditor: View {
    let session: LabSession
    @State private var draft: SymbolPalette
    @State private var text: [UInt8: String] = [:]
    @State private var search = ""
    @State private var preview: CGImage?
    @State private var snapshot: (CellRect, [TileSnapshot])?
    @State private var refreshPending = false

    init(session: LabSession) {
        self.session = session
        _draft = State(initialValue: session.symbolPalette)
    }

    private var count: Int { session.rule.symbolCount }
    private var valid: Bool {
        text.allSatisfy { SymbolColour(index: $0.key, hex: $0.value) != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Symbol colours").font(.title2.bold())
                Spacer()
                Picker("Base palette", selection: $draft.baseName) {
                    ForEach(Palettes.all) { Text($0.name).tag($0.name) }
                }
                .fixedSize()
                .accessibilityIdentifier("colourBase")
            }
            HStack(alignment: .top, spacing: 18) {
                previewPane.frame(width: 230)
                editorPane
            }
            Divider()
            HStack {
                Button("Reset All") {
                    text.removeAll()
                    draft.overrides.removeAll()
                }
                .disabled(draft.overrides.isEmpty && text.isEmpty)
                .accessibilityIdentifier("resetAllColours")
                if !valid {
                    Text("Use six hex digits, such as #0072B2.")
                        .foregroundStyle(.red).font(.caption)
                }
                Spacer()
                Button("Cancel") { session.editingColours = false }
                    .keyboardShortcut(.cancelAction)
                Button("Done") { session.commitColours(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
                    .accessibilityIdentifier("commitColours")
            }
        }
        .padding(20)
        .frame(width: 640, height: 440)
        .task {
            await session.settleRebuild()
            guard !Task.isCancelled else { return }
            let controller = session.controller
            let result = await controller.imageRegion(visible: nil, pixelLimit: 512 * 512)
            guard controller === session.controller, !Task.isCancelled else { return }
            snapshot = result
            refresh()
        }
        .onChange(of: draft) {
            // A drag on the system colour panel can emit many updates per frame.
            guard !refreshPending else { return }
            refreshPending = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(16))
                refreshPending = false
                refresh()
            }
        }
        .onDisappear { session.editingColours = false }
    }

    private func refresh() {
        guard session.editingColours else { return }
        session.previewColours(draft)
        if let (rect, tiles) = snapshot {
            preview = LabSession.composeImage(rect: rect, tiles: tiles, colors: session.palette.colors)
        }
    }

    private var previewPane: some View {
        let palette = draft.resolved
        return VStack(alignment: .leading, spacing: 9) {
            ZStack {
                Color(rgba: palette.background)
                if let preview {
                    Image(decorative: preview, scale: 1)
                        .interpolation(.none).resizable().scaledToFit().padding(12)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 32))], spacing: 6) {
                        ForEach(0..<min(count, 24), id: \.self) { index in
                            RoundedRectangle(cornerRadius: 4).fill(Color(rgba: palette.colors[index]))
                                .frame(height: 30)
                        }
                    }.padding(10)
                }
            }
            .frame(height: 212)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.secondary.opacity(0.4)))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(preview == nil ? "Palette sample" : "Symbol colours at sheet opening")
            Text("\(draft.overrides.count) custom · \(count - draft.overrides.count) automatic")
                .font(.callout).monospacedDigit()
                .accessibilityIdentifier("colourCounts")
            if let warning = draft.warning(symbolCount: count) {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Custom colours stay with this experiment when the base palette changes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var editorPane: some View {
        let palette = draft.resolved
        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                if count > 8 {
                    HStack {
                        TextField("Symbol, e.g. b", text: $search)
                            .textFieldStyle(.roundedBorder)
                        let index = (0..<count).first {
                            RuleTableCodec.symbolText(UInt8($0)) == search.trimmingCharacters(in: .whitespaces)
                        }
                        Button("Go") {
                            if let index { proxy.scrollTo(index, anchor: .center) }
                        }
                        .disabled(index == nil)
                    }
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<count, id: \.self) { index in
                            row(UInt8(index), colour: palette.colors[index]).id(index)
                            if index + 1 < count { Divider() }
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                Text("a sets the blank cell and canvas background. Colours use sRGB.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ index: UInt8, colour: SIMD4<Float>) -> some View {
        let name = RuleTableCodec.symbolText(index)
        let automatic = draft.overrides[index] == nil
        let hex = SymbolColour(index: index, rgba: colour).hex
        let entry = Binding<String>(
            get: { text[index] ?? hex },
            set: { value in
                // Focusing another field can write an untouched value back.
                guard value != (text[index] ?? hex) else { return }
                text[index] = value
                if let rgb = SymbolColour(index: index, hex: value) { draft.overrides[index] = rgb }
            })
        return HStack(spacing: 10) {
            VStack(alignment: .leading) {
                Text(index == 0 ? "a · Blank" : name).font(.body.monospaced().weight(.medium))
                Text(automatic ? "Automatic" : "Custom").font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 84, alignment: .leading)
            ColorPicker("Colour for \(name)", selection: Binding(
                get: { Color(rgba: colour) },
                set: { value in
                    guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
                    let selected = SymbolColour(index: index, rgba: SIMD4(
                        Float(rgb.redComponent), Float(rgb.greenComponent), Float(rgb.blueComponent), 1))
                    // SwiftUI writes the current colour back as a well mounts.
                    // Never turn that echo into a pinned colour.
                    guard selected.hex != hex else { return }
                    text[index] = nil
                    draft.overrides[index] = selected
                }), supportsOpacity: false)
                .labelsHidden()
                .accessibilityLabel("Colour for \(name)")
                .accessibilityValue("\(hex), \(automatic ? "automatic" : "custom")")
            TextField("#RRGGBB", text: entry)
                .font(.body.monospaced()).textFieldStyle(.roundedBorder).frame(width: 100)
                .accessibilityLabel("Hex colour for \(name)")
                .accessibilityIdentifier("symbolHex-\(index)")
                .foregroundStyle(SymbolColour(index: index, hex: entry.wrappedValue) == nil
                    ? Color.red : Color.primary)
            Spacer()
            Button("Reset") {
                draft.overrides[index] = nil
                text[index] = nil
            }
            .disabled(automatic && text[index] == nil)
            .accessibilityLabel("Reset colour for \(name)")
            .accessibilityIdentifier("resetColour-\(index)")
        }
        .padding(.vertical, 9)
    }
}

private extension Color {
    init(rgba: SIMD4<Float>) {
        self.init(.sRGB, red: Double(rgba.x), green: Double(rgba.y), blue: Double(rgba.z))
    }
}

extension SymbolPalette {
    /// Hints only. Deliberate grouping by colour is supported.
    func warning(symbolCount: Int) -> String? {
        let palette = resolved
        func luminance(_ rgb: SIMD4<Float>) -> Double {
            let v = [rgb.x, rgb.y, rgb.z].map { component in
                let c = Double(component)
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return v[0] * 0.2126 + v[1] * 0.7152 + v[2] * 0.0722
        }
        var first: [String: String] = [:]
        let bg = luminance(palette.background)
        var hint: String?
        for i in 0..<symbolCount {
            let colour = palette.colors[i]
            let hex = SymbolColour(index: UInt8(i), rgba: colour).hex
            let name = RuleTableCodec.symbolText(UInt8(i))
            if let other = first[hex] { return "\(other) and \(name) share a colour." }
            first[hex] = name
            let value = luminance(colour)
            if i > 0, (max(bg, value) + 0.05) / (min(bg, value) + 0.05) < 1.6 {
                hint = "\(name) has low contrast against the background."
            }
            for overlay in [palette.trackColor, palette.headFill, SIMD4<Float>(0.96, 0.10, 0.72, 1)] {
                if simd_distance(colour, overlay) < 0.10 {
                    hint = "\(name) is close to a track, head or trail colour."
                }
            }
        }
        return hint
    }
}
