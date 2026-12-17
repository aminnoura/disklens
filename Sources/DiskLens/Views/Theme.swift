import SwiftUI
import DiskLensCore

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

extension FileCategory {
    var color: Color { Color(hex: colorHex) }
}

enum Palette {
    static let unaccounted = Color(hex: 0x5E606B)
    static let purgeable = Color(hex: 0x9DB4E8)
    static let free = Color.secondary.opacity(0.12)
    static let small = Color.gray.opacity(0.35)

    /// Color for the n-th top-level slice of a chart, shaded by depth.
    static func slice(hue: Double, depth: Int, highlighted: Bool = false) -> Color {
        let d = Double(max(0, depth - 1))
        return Color(hue: hue,
                     saturation: max(0.18, 0.62 - d * 0.1),
                     brightness: min(0.98, (highlighted ? 0.98 : 0.86) + d * 0.03))
    }

    static func hue(forIndex i: Int) -> Double {
        (0.58 + Double(i) * 0.618_034).truncatingRemainder(dividingBy: 1)
    }
}

extension Date {
    var shortText: String {
        self == .distantPast ? "—" : formatted(date: .abbreviated, time: .omitted)
    }
    var relativeText: String {
        self == .distantPast ? "—" : formatted(.relative(presentation: .named))
    }
}

/// Icon for a node: category-colored for files, folder for folders.
struct NodeIcon: View {
    let node: FileNode
    var body: some View {
        if node.isFolder {
            Image(systemName: "folder.fill").foregroundStyle(.blue.opacity(0.75))
        } else {
            Image(systemName: node.category.symbol).foregroundStyle(node.category.color)
        }
    }
}

/// A thin horizontal proportion bar.
struct ShareBar: View {
    let fraction: Double
    var color: Color = .accentColor
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.15))
                Capsule().fill(color).frame(width: max(2, g.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 6)
    }
}

struct Pill: View {
    let text: String
    var color: Color = .secondary
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

struct StatTile: View {
    let title: String
    let value: String
    var detail: String? = nil
    var symbol: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.title3.weight(.semibold)).monospacedDigit()
                if let detail { Text(detail).font(.caption2).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }
}
