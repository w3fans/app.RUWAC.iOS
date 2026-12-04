#if canImport(SwiftUI)
import SwiftUI
#else
import Foundation
#endif

struct TerminalOutput {
    struct Run: Equatable {
        var text: String
        let style: Style

        var displayText: String {
            guard style.hidden else { return text }
            return String(text.map { $0 == "\n" || $0 == "\t" ? $0 : " " })
        }
    }

    struct Style: Equatable {
        var foreground: UInt32?
        var background: UInt32?
        var bold = false
        var dim = false
        var italic = false
        var underline = false
        var inverse = false
        var hidden = false
        var strike = false

        mutating func apply(_ parameters: String) {
            let fields = parameters.split(separator: ";", omittingEmptySubsequences: false)
            let codes = fields.map { $0.isEmpty ? 0 : Int($0) }
            var index = 0
            while index < codes.count {
                let field = fields[index]
                let code = codes[index] ?? -1
                index += 1
                if field.contains(":") {
                    applyColonColor(field)
                    continue
                }
                switch code {
                case 0: self = Style()
                case 1: bold = true
                case 2: dim = true
                case 3: italic = true
                case 4: underline = true
                case 7: inverse = true
                case 8: hidden = true
                case 9: strike = true
                case 22:
                    bold = false
                    dim = false
                case 23: italic = false
                case 24: underline = false
                case 27: inverse = false
                case 28: hidden = false
                case 29: strike = false
                case 30...37: foreground = Self.palette(code - 30)
                case 39: foreground = nil
                case 40...47: background = Self.palette(code - 40)
                case 49: background = nil
                case 90...97: foreground = Self.palette(code - 90 + 8)
                case 100...107: background = Self.palette(code - 100 + 8)
                case 38, 48:
                    guard index < codes.count else { return }
                    let mode = codes[index]
                    index += 1
                    let color: UInt32?
                    switch mode {
                    case 5:
                        guard index < codes.count else { return }
                        color = codes[index].flatMap { (0...255).contains($0) ? Self.palette($0) : nil }
                        index += 1
                    case 2:
                        guard index + 2 < codes.count else { return }
                        let channels = codes[index..<(index + 3)].compactMap { $0.flatMap { UInt8(exactly: $0) } }
                        color = channels.count == 3 ? Self.rgb(channels[0], channels[1], channels[2]) : nil
                        index += 3
                    default:
                        // The arity of an unrecognized extended color mode is unknown.
                        return
                    }
                    if let color {
                        if code == 38 { foreground = color } else { background = color }
                    }
                default: break
                }
            }
        }

        private mutating func applyColonColor(_ field: Substring) {
            let parts = field.split(separator: ":", omittingEmptySubsequences: false)
            guard let command = Int(parts[0]), command == 38 || command == 48 else { return }
            let color: UInt32
            switch (parts[1], parts.count) {
            case ("5", 3):
                guard let index = UInt8(parts[2]) else { return }
                color = Self.palette(Int(index))
            case ("2", 6):
                // The optional color-space identifier precedes the three RGB channels.
                guard let red = UInt8(parts[3]), let green = UInt8(parts[4]),
                      let blue = UInt8(parts[5]) else { return }
                color = Self.rgb(red, green, blue)
            default:
                return
            }
            if command == 38 { foreground = color } else { background = color }
        }

        // RUWAC's vivid base palette, followed by the xterm cube and grayscale ramp.
        private static let base: [UInt32] = [
            0x171421, 0xc01c28, 0x26a269, 0xc88800, 0x3584e4, 0xa347ba, 0x2aa1b3, 0xd0cfcc,
            0x5e5c64, 0xf66151, 0x33da7a, 0xe9ad0c, 0x2a7bde, 0xc061cb, 0x33c7de, 0xffffff,
        ]
        private static let levels: [UInt8] = [0, 95, 135, 175, 215, 255]

        private static func palette(_ index: Int) -> UInt32 {
            if index < 16 { return base[index] }
            if index < 232 {
                let cube = index - 16
                return rgb(levels[cube / 36], levels[cube / 6 % 6], levels[cube % 6])
            }
            let gray = UInt8(8 + 10 * (index - 232))
            return rgb(gray, gray, gray)
        }

        private static func rgb(_ red: UInt8, _ green: UInt8, _ blue: UInt8) -> UInt32 {
            (UInt32(red) << 16) | (UInt32(green) << 8) | UInt32(blue)
        }
    }

    let runs: [Run]
    let plainText: String

    var speechExcerpt: String {
        let visible = runs.reduce(into: "") { text, run in
            if run.style.hidden {
                text.append(contentsOf: run.text.filter { $0 == "\n" || $0 == "\t" })
            } else {
                text.append(contentsOf: run.text)
            }
        }
        return visible.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func speechChunks(_ text: String) -> [String] {
        var remainder = text[...]
        var chunks: [String] = []
        while !remainder.isEmpty {
            let limit = remainder.index(remainder.startIndex, offsetBy: 3_500, limitedBy: remainder.endIndex)
                ?? remainder.endIndex
            let boundary: String.Index
            if limit != remainder.endIndex, let space = remainder[..<limit].lastIndex(where: \.isWhitespace) {
                boundary = remainder.index(after: space)
            } else {
                boundary = limit
            }
            chunks.append(String(remainder[..<boundary]))
            remainder = remainder[boundary...]
        }
        return chunks
    }

    init(_ raw: String, format: CaptureFormat?) {
        let scalars = raw.unicodeScalars
        var cursor = scalars.startIndex
        var text = String.UnicodeScalarView()
        var style = Style()
        var runs: [Run] = []

        while cursor != scalars.endIndex {
            let scalar = scalars[cursor]
            scalars.formIndex(after: &cursor)
            if let parameters = Self.consumeEscape(scalar, in: scalars, cursor: &cursor) {
                guard !parameters.isEmpty else { continue }
                var nextStyle = style
                nextStyle.apply(parameters)
                if format != .ansi { nextStyle = Style(hidden: nextStyle.hidden) }
                if nextStyle != style {
                    if !text.isEmpty { runs.append(Run(text: String(text), style: style)) }
                    text.removeAll(keepingCapacity: true)
                    style = nextStyle
                }
            } else if scalar.value == 9 || scalar.value == 10
                        || (scalar.value >= 32 && !(0x7f...0x9f).contains(scalar.value)) {
                // Keep Unicode format scalars such as ZWJ, along with line feeds and tabs.
                text.append(scalar)
            }
        }
        if !text.isEmpty { runs.append(Run(text: String(text), style: style)) }
        self.runs = runs
        plainText = runs.map(\.displayText).joined()
    }

    /// Returns nil for ordinary text and an empty string for consumed non-SGR controls.
    private static func consumeEscape(
        _ scalar: Unicode.Scalar, in scalars: String.UnicodeScalarView, cursor: inout String.Index
    ) -> String? {
        var introducer = scalar.value
        if introducer == 0x1b {
            guard cursor != scalars.endIndex else { return "" }
            switch scalars[cursor].value {
            case 0x5b: introducer = 0x9b       // CSI
            case 0x5d: introducer = 0x9d       // OSC
            case 0x50, 0x58, 0x5e, 0x5f: introducer = 0x90
            default:
                while cursor != scalars.endIndex, (0x20...0x2f).contains(scalars[cursor].value) {
                    scalars.formIndex(after: &cursor)
                }
                if cursor != scalars.endIndex, (0x30...0x7e).contains(scalars[cursor].value) {
                    scalars.formIndex(after: &cursor)
                }
                return ""
            }
            scalars.formIndex(after: &cursor)
        }

        switch introducer {
        case 0x9b:
            let start = cursor
            var count = 0
            var sgrParameters = true
            while cursor != scalars.endIndex {
                let byte = scalars[cursor].value
                if (0x40...0x7e).contains(byte) {
                    let end = cursor
                    scalars.formIndex(after: &cursor)
                    guard byte == 0x6d, sgrParameters, count <= 128 else { return "" }
                    return count == 0 ? "0" : String(scalars[start..<end])
                }
                guard (0x20...0x3f).contains(byte) else { return "" }
                sgrParameters = sgrParameters && (0x30...0x3b).contains(byte)
                count += 1
                scalars.formIndex(after: &cursor)
            }
            return ""
        case 0x90, 0x98, 0x9d, 0x9e, 0x9f:
            while cursor != scalars.endIndex {
                let byte = scalars[cursor].value
                scalars.formIndex(after: &cursor)
                if byte == 0x9c || (introducer == 0x9d && byte == 7) { break }
                if byte == 0x1b, cursor != scalars.endIndex, scalars[cursor].value == 0x5c {
                    scalars.formIndex(after: &cursor)
                    break
                }
            }
            return ""
        default:
            return nil
        }
    }

    #if canImport(SwiftUI)
    func attributedText(foreground: Color, background: Color) -> AttributedString {
        var text = AttributedString()
        for run in runs {
            let style = run.style
            var ink = style.foreground.map(Self.color) ?? foreground
            var paper = style.background.map(Self.color) ?? background
            if style.inverse { swap(&ink, &paper) }

            var segment = AttributedString(run.displayText)
            segment.foregroundColor = style.hidden ? paper : ink.opacity(style.dim ? 0.65 : 1)
            if style.inverse || style.background != nil { segment.backgroundColor = paper }
            var font = Font.system(.body, design: .monospaced)
            if style.bold { font = font.bold() }
            if style.italic { font = font.italic() }
            segment.font = font
            if style.underline { segment.underlineStyle = .single }
            if style.strike { segment.strikethroughStyle = .single }
            text += segment
        }
        return text
    }

    private static func color(_ rgb: UInt32) -> Color {
        Color(
            red: Double(rgb >> 16) / 255,
            green: Double((rgb >> 8) & 0xff) / 255,
            blue: Double(rgb & 0xff) / 255
        )
    }
    #endif
}
