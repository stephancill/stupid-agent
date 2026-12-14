// iOS-only, like the rest of the widget runtime; `swift test` builds the package on macOS.
#if os(iOS)
import Foundation

extension ScriptWidgetSnapshot {
    /// The widget as text, one element per line and stacks indented, for a model that can't see the picture:
    /// `text "21°" bold 34 #FFFFFF`.
    public var outline: String {
        var lines = ["background \(Self.describe(background))"]
        Self.append(elements, depth: 0, to: &lines)
        return lines.joined(separator: "\n")
    }

    private static func append(_ elements: [ScriptWidgetElement], depth: Int, to lines: inout [String]) {
        let indent = String(repeating: "  ", count: depth)
        for element in elements {
            switch element {
            case let .text(text):
                var parts = ["text \"\(text.text)\"", describe(text.font), hex(text.color)]
                if text.lineLimit > 0 { parts.append("\(text.lineLimit) lines") }
                if text.opacity < 1 { parts.append("opacity \(text.opacity)") }
                lines.append(indent + parts.joined(separator: " "))
            case let .image(image):
                let size = image.width.flatMap { width in image.height.map { "\(Int(width))×\(Int($0))" } }
                lines.append(indent + ["image", size].compactMap { $0 }.joined(separator: " "))
            case let .spacer(length):
                lines.append(indent + (length > 0 ? "spacer \(Int(length))" : "spacer (expands)"))
            case let .stack(stack):
                lines.append(indent + "stack \(stack.horizontal ? "horizontal" : "vertical")")
                append(stack.elements, depth: depth + 1, to: &lines)
            }
        }
    }

    private static func describe(_ background: ScriptWidgetBackground) -> String {
        switch background {
        case let .color(color): hex(color)
        case let .gradient(gradient): "gradient " + gradient.colors.map(hex).joined(separator: " → ")
        case .image: "image"
        }
    }

    private static func describe(_ font: ScriptWidgetFont) -> String {
        var parts: [String] = []
        // UIFont's weights: medium 0.23, semibold 0.3, bold 0.4, heavy 0.56, black 0.62; light ones are negative.
        switch font.weight {
        case 0.5...: parts.append("heavy")
        case 0.4...: parts.append("bold")
        case 0.3...: parts.append("semibold")
        case 0.2...: parts.append("medium")
        case ..<(-0.2): parts.append("light")
        default: break
        }
        if font.rounded { parts.append("rounded") }
        if font.monospaced { parts.append("monospaced") }
        if font.italic { parts.append("italic") }
        if !font.system, let name = font.name { parts.append(name) }
        parts.append(String(Int(font.size.rounded())))
        return parts.joined(separator: " ")
    }

    private static func hex(_ color: ScriptWidgetColor) -> String {
        let channel = { (value: Double) in String(format: "%02X", Int((max(0, min(1, value)) * 255).rounded())) }
        let rgb = "#" + channel(color.red) + channel(color.green) + channel(color.blue)
        return color.alpha < 1 ? rgb + channel(color.alpha) : rgb
    }
}
#endif
