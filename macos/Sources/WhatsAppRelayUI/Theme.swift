import AppKit
import SwiftUI

/// Colours, cards, pills and buttons shared by every screen.
enum Theme {
    static let brand = Color(light: "#16a34a", dark: "#22c55e")
    static let green = Color(light: "#16a34a", dark: "#4ade80")
    static let amber = Color(light: "#d97706", dark: "#fbbf24")
    static let red = Color(light: "#dc2626", dark: "#f87171")
    static let blue = Color(light: "#2563eb", dark: "#60a5fa")
    static let teal = Color(light: "#0d9488", dark: "#2dd4bf")
    static let purple = Color(light: "#9333ea", dark: "#c084fc")
    static let orange = Color(light: "#ea580c", dark: "#fb923c")
    static let slate = Color(light: "#64748b", dark: "#94a3b8")
    static let linkedIn = Color(hex: "#0a66c2")

    static let cardFill = Color(light: "#ffffff", dark: "#25252a").opacity(0.75)
    /// Strong enough that each card reads as its own panel against the window.
    static let cardStroke = Color(light: "#8f99aa", dark: "#5f6575")

    static let brandNS = NSColor(srgbRed: 0.145, green: 0.827, blue: 0.4, alpha: 1)  // #25D366
}

extension Health {
    var color: Color {
        switch self {
        case .healthy: return Theme.green
        case .working: return Theme.amber
        case .broken: return Theme.red
        case .unknown: return Theme.slate
        }
    }

    var nsColor: NSColor {
        switch self {
        case .healthy: return Theme.brandNS
        case .working: return .systemOrange
        case .broken: return .systemRed
        case .unknown: return .secondaryLabelColor
        }
    }
}

extension Color {
    init(hex: String) {
        let v = UInt64(hex.dropFirst(), radix: 16) ?? 0
        self.init(.sRGB, red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255,
                  blue: Double(v & 0xff) / 255, opacity: 1)
    }

    /// A colour with its own light and dark step, not an automatic flip.
    init(light: String, dark: String) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(Color(hex: isDark ? dark : light))
        })
    }
}

/// A rounded panel with a tinted title band.
struct Card<Content: View>: View {
    var title: String?
    var symbol: String?
    var tint: Color = Theme.brand
    var trailing: AnyView?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                HStack(spacing: 7) {
                    if let symbol {
                        Image(systemName: symbol).font(.callout.weight(.bold)).foregroundStyle(tint)
                    }
                    Text(title).font(.headline)
                    Spacer()
                    trailing
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12, style: .continuous).fill(tint.opacity(0.13)))
                .overlay(alignment: .bottom) { Rectangle().fill(tint.opacity(0.35)).frame(height: 1) }
            }
            VStack(alignment: .leading, spacing: 10) { content }.padding(12)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.cardStroke, lineWidth: 1.5))
        .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
    }
}

/// A coloured capsule: status in the header, small facts in cards.
struct Pill: View {
    let text: String
    var symbol: String?
    var color: Color
    var large = false

    var body: some View {
        HStack(spacing: large ? 6 : 3) {
            if let symbol {
                Image(systemName: symbol)
            } else if large {
                Circle().fill(color).frame(width: 8, height: 8)
            }
            Text(text)
        }
        .font(large ? .callout.weight(.semibold) : .caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, large ? 12 : 7).padding(.vertical, large ? 6 : 3)
        .background(Capsule().fill(color.opacity(0.14)))
        .fixedSize()
    }
}

/// A coloured square with a white symbol: the app's tile, stat tiles.
struct SymbolTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 26

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(LinearGradient(colors: [color, color.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            .frame(width: size, height: size)
            .overlay(Image(systemName: symbol).font(.system(size: size * 0.48, weight: .semibold)).foregroundStyle(.white))
    }
}

/// Solid capsule: the main action of a card.
struct FilledButton: ButtonStyle {
    var color: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(LinearGradient(colors: [color, color.opacity(0.82)], startPoint: .top, endPoint: .bottom)))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
    }
}

/// Tinted capsule: secondary actions.
struct PillButton: ButtonStyle {
    var color: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 11).padding(.vertical, 5)
            .background(Capsule().fill(color.opacity(configuration.isPressed ? 0.24 : 0.13)))
            .contentShape(Capsule())
    }
}

/// Menu bar image: a speech bubble reading "WA", in the health colour (green, orange, red),
/// so it reads as the WhatsApp relay at a glance. MenuBarExtra draws SwiftUI labels as
/// templates (monochrome), so the coloured version has to be a non-template NSImage.
enum MenuBarIcon {
    static func image(health: Health) -> NSImage {
        let color = health.nsColor
        let size = NSSize(width: 24, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .regular)
                .applying(.init(paletteColors: [color]))
            guard let bubble = NSImage(systemSymbolName: "bubble.left.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return false }
            let frame = NSRect(x: (size.width - bubble.size.width) / 2, y: (size.height - bubble.size.height) / 2,
                               width: bubble.size.width, height: bubble.size.height)
            bubble.draw(in: frame)
            let text = NSAttributedString(string: "WA", attributes: [
                .font: NSFont.systemFont(ofSize: 8.5, weight: .heavy),
                .foregroundColor: NSColor.white,
                .kern: -0.2,
            ])
            let textSize = text.size()
            // The bubble's body sits above its tail, so centre the letters a little high.
            text.draw(at: NSPoint(x: frame.midX - textSize.width / 2, y: frame.minY + frame.height * 0.56 - textSize.height / 2))
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "WhatsApp Relay UI"
        return image
    }
}

/// Lays children out left to right and wraps to a new line when the row is full,
/// so a row of pills never pushes its card wider than the window.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let needed = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if needed > maxWidth, !row.indices.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
