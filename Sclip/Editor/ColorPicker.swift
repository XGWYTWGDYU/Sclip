import AppKit
import SwiftUI

/// Custom color picker shown in a popover from the editor toolbar.
@MainActor
final class ColorPickerState: ObservableObject {
    @Published var hue: CGFloat = 0
    @Published var saturation: CGFloat = 1
    @Published var brightness: CGFloat = 1
    @Published var recent: [NSColor] = []
    var onChange: ((NSColor) -> Void)?
    var onSample: (() -> Void)?
    private static let recentKey = "editorRecentColors"

    init() {
        recent = (UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []).compactMap(NSColor.init(hex:))
    }

    var color: NSColor { NSColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1) }

    func set(_ color: NSColor) {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        // Keep the hue when picking grays so the square doesn't jump to red.
        if s > 0.01 && b > 0.01 { hue = h }
        saturation = s
        brightness = b
    }

    func changed() { onChange?(color) }

    /// Remembered when the popover closes, newest first.
    func commit() {
        let hex = color.hexString
        var list = recent.map(\.hexString).filter { $0 != hex }
        list.insert(hex, at: 0)
        list = Array(list.prefix(10))
        UserDefaults.standard.set(list, forKey: Self.recentKey)
        recent = list.compactMap(NSColor.init(hex:))
    }
}

struct ColorPickerView: View {
    @ObservedObject var state: ColorPickerState
    @State private var hexText = ""
    private let width: CGFloat = 232

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            saturationBrightness
            hueBar
            HStack(spacing: 10) {
                Circle().fill(Color(nsColor: state.color))
                    .frame(width: 28, height: 28)
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
                    .shadow(color: Color(nsColor: state.color).opacity(0.45), radius: 5, y: 1)
                HStack(spacing: 2) {
                    Text("#").foregroundStyle(.secondary)
                    TextField("", text: $hexText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .onSubmit(applyHex)
                }
                .padding(.horizontal, 8).frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.06)))
                EyedropperButton { state.onSample?() }
            }
            if !state.recent.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("最近使用").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(state.recent.prefix(8), id: \.hexString) { color in
                            Button {
                                state.set(color)
                                state.changed()
                            } label: {
                                Circle().fill(Color(nsColor: color)).frame(width: 20, height: 20)
                                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: width + 28)
        .onAppear { hexText = state.color.hexString }
        .onChange(of: state.hue) { _, _ in hexText = state.color.hexString }
        .onChange(of: state.saturation) { _, _ in hexText = state.color.hexString }
        .onChange(of: state.brightness) { _, _ in hexText = state.color.hexString }
    }

    private var saturationBrightness: some View {
        let size = CGSize(width: width, height: 150)
        return ZStack(alignment: .topLeading) {
            // Only the gradients are clipped; the knob may overhang the rounded edge.
            ZStack {
                Rectangle().fill(Color(hue: state.hue, saturation: 1, brightness: 1))
                LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
            Circle()
                .strokeBorder(.white, lineWidth: 2.5)
                .background(Circle().fill(Color(nsColor: state.color)))
                .frame(width: 18, height: 18)
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                .offset(x: state.saturation * size.width - 9, y: (1 - state.brightness) * size.height - 9)
                .allowsHitTesting(false)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            state.saturation = min(1, max(0, value.location.x / size.width))
            state.brightness = min(1, max(0, 1 - value.location.y / size.height))
            state.changed()
        })
    }

    private var hueBar: some View {
        let hues = stride(from: 0.0, through: 1.0, by: 1.0 / 12).map { Color(hue: $0, saturation: 1, brightness: 1) }
        return ZStack(alignment: .leading) {
            Capsule().fill(LinearGradient(colors: hues, startPoint: .leading, endPoint: .trailing))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
            Circle()
                .strokeBorder(.white, lineWidth: 2.5)
                .background(Circle().fill(Color(hue: state.hue, saturation: 1, brightness: 1)))
                .frame(width: 18, height: 18)
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                .offset(x: state.hue * (width - 18))
                .allowsHitTesting(false)
        }
        .frame(width: width, height: 14)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            state.hue = min(1, max(0, (value.location.x - 9) / (width - 18)))
            if state.saturation < 0.05 { state.saturation = 1 }
            if state.brightness < 0.05 { state.brightness = 1 }
            state.changed()
        })
    }

    private func applyHex() {
        guard let color = NSColor(hex: hexText) else { hexText = state.color.hexString; return }
        state.set(color)
        state.changed()
    }
}

extension NSColor {
    convenience init?(hex: String) {
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).uppercased()
        guard clean.count == 6, let value = UInt32(clean, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
    var hexString: String {
        let rgb = usingColorSpace(.sRGB) ?? self
        return String(format: "%02X%02X%02X", Int((rgb.redComponent * 255).rounded()), Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
    }
}

private struct EyedropperButton: View {
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: "eyedropper.halffull")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 28)
                .foregroundStyle(hovering ? Color.accentColor : Color.primary.opacity(0.75))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(hovering ? 0.1 : 0.06)))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("从屏幕取色")
    }
}
