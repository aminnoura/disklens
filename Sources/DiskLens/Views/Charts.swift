import SwiftUI
import DiskLensCore

/// What the pointer is over in a chart: a node, or the "smaller items" remainder of a folder.
struct HoverInfo: Equatable {
    let node: FileNode?
    let parent: FileNode
    let size: Int64
    let count: Int

    static func == (a: HoverInfo, b: HoverInfo) -> Bool { a.node === b.node && a.parent === b.parent && a.size == b.size }

    var title: String { node?.name ?? "\(count.formatted()) smaller items" }
}

// MARK: - Sunburst

struct SunArc {
    let node: FileNode?
    let parent: FileNode
    let start: Double
    let end: Double
    let depth: Int
    let hue: Double
    let size: Int64
    let count: Int
}

enum SunburstLayout {
    static func build(root: FileNode, logical: Bool, maxDepth: Int, minAngle: Double = 0.004) -> [SunArc] {
        var arcs: [SunArc] = []
        func visit(_ n: FileNode, _ s: Double, _ e: Double, _ depth: Int, _ hue: Double?) {
            let total = Double(n.size(logical: logical))
            guard total > 0 else { return }
            let span = e - s
            var a = s
            var shownCount = 0
            let kids = n.children.sorted { $0.size(logical: logical) > $1.size(logical: logical) }
            for (i, c) in kids.enumerated() {
                let cs = c.size(logical: logical)
                let w = span * Double(cs) / total
                if w < minAngle { break }
                let h = hue ?? Palette.hue(forIndex: i)
                arcs.append(SunArc(node: c, parent: n, start: a, end: a + w, depth: depth, hue: h, size: cs,
                                   count: c.isFolder ? c.itemCount : 1))
                if c.isDirectory && !c.children.isEmpty && depth < maxDepth { visit(c, a, a + w, depth + 1, h) }
                a += w
                shownCount += 1
            }
            if e - a >= minAngle {
                let rest = Int64((e - a) / span * total)
                let count = Int(n.smallCount) + (kids.count - shownCount)
                arcs.append(SunArc(node: nil, parent: n, start: a, end: e, depth: depth, hue: hue ?? 0, size: rest, count: count))
            }
        }
        visit(root, 0, 2 * .pi, 1, nil)
        return arcs
    }
}

struct SunburstChart: View {
    @Environment(AppModel.self) private var model
    let root: FileNode
    @Binding var hover: HoverInfo?
    let maxDepth = 5

    var body: some View {
        GeometryReader { geo in
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let radius = max(40, min(geo.size.width, geo.size.height) / 2 - 10)
            let r0 = radius * 0.24
            let ring = (radius - r0) / CGFloat(maxDepth)
            let _ = model.revision
            let arcs = SunburstLayout.build(root: root, logical: model.logicalSizes, maxDepth: maxDepth)
            let selected = model.exploreSelection

            Canvas { ctx, _ in
                for arc in arcs {
                    let rIn = r0 + CGFloat(arc.depth - 1) * ring
                    let path = Self.arcPath(center: center, rIn: rIn + 0.5, rOut: rIn + ring - 0.5, start: arc.start, end: arc.end)
                    let isHover = hover.map { $0.node != nil ? $0.node === arc.node : ($0.parent === arc.parent && arc.node == nil) } ?? false
                    ctx.fill(path, with: .color(color(arc, highlighted: isHover)))
                    if let n = arc.node, n === selected {
                        ctx.stroke(path, with: .color(.primary), lineWidth: 2)
                    }
                    // Labels on wide arcs.
                    let mid = (arc.start + arc.end) / 2 - .pi / 2
                    let rMid = rIn + ring / 2
                    if (arc.end - arc.start) * rMid > 56 && ring > 26 {
                        let pt = CGPoint(x: center.x + cos(mid) * rMid, y: center.y + sin(mid) * rMid)
                        ctx.draw(Text(Self.short(arc.node?.name ?? "…", 12)).font(.system(size: 10, weight: .medium)).foregroundStyle(.white),
                                 at: pt, anchor: .center)
                    }
                }
                let centerCircle = Path(ellipseIn: CGRect(x: center.x - r0 + 2, y: center.y - r0 + 2, width: 2 * r0 - 4, height: 2 * r0 - 4))
                ctx.fill(centerCircle, with: .color(Color.secondary.opacity(0.1)))
                ctx.draw(Text(Self.short(root.parent == nil ? model.scanRootName : root.name, 18)).font(.headline), at: CGPoint(x: center.x, y: center.y - 10))
                ctx.draw(Text(model.sizeText(root)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary), at: CGPoint(x: center.x, y: center.y + 10))
                if root.parent != nil {
                    ctx.draw(Text("click to go up").font(.caption2).foregroundStyle(.tertiary), at: CGPoint(x: center.x, y: center.y + 28))
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    let arc = Self.hit(p, center: center, r0: r0, ring: ring, arcs: arcs)
                    hover = arc.map { HoverInfo(node: $0.node, parent: $0.parent, size: $0.size, count: $0.count) }
                case .ended:
                    hover = nil
                }
            }
            .onTapGesture { p in
                let d = hypot(p.x - center.x, p.y - center.y)
                if d < r0 { model.goUp(); return }
                guard let arc = Self.hit(p, center: center, r0: r0, ring: ring, arcs: arcs) else { return }
                if let n = arc.node {
                    if n.isDirectory && !n.children.isEmpty { model.explore(n) } else { model.exploreSelection = n }
                } else {
                    model.explore(arc.parent)
                }
            }
            .contextMenu {
                if let n = hover?.node { NodeMenu(nodes: [n]) }
            }
        }
    }

    private func color(_ arc: SunArc, highlighted: Bool) -> Color {
        guard let n = arc.node else { return Palette.small.opacity(highlighted ? 0.8 : 0.55) }
        if !n.isDirectory || n.isPackage {
            return n.category.color.opacity(highlighted ? 1 : 0.82)
        }
        return Palette.slice(hue: arc.hue, depth: arc.depth, highlighted: highlighted)
    }

    static func short(_ s: String, _ n: Int) -> String {
        s.count <= n ? s : String(s.prefix(n - 1)) + "…"
    }

    static func arcPath(center: CGPoint, rIn: CGFloat, rOut: CGFloat, start: Double, end: Double) -> Path {
        var p = Path()
        let steps = max(2, Int((end - start) / 0.025))
        func pt(_ r: CGFloat, _ a: Double) -> CGPoint {
            CGPoint(x: center.x + cos(a - .pi / 2) * r, y: center.y + sin(a - .pi / 2) * r)
        }
        for i in 0...steps {
            let a = start + (end - start) * Double(i) / Double(steps)
            i == 0 ? p.move(to: pt(rOut, a)) : p.addLine(to: pt(rOut, a))
        }
        for i in stride(from: steps, through: 0, by: -1) {
            p.addLine(to: pt(rIn, start + (end - start) * Double(i) / Double(steps)))
        }
        p.closeSubpath()
        return p
    }

    static func hit(_ p: CGPoint, center: CGPoint, r0: CGFloat, ring: CGFloat, arcs: [SunArc]) -> SunArc? {
        let dx = p.x - center.x, dy = p.y - center.y
        let r = hypot(dx, dy)
        guard r >= r0 else { return nil }
        let depth = Int((r - r0) / ring) + 1
        var a = atan2(Double(dy), Double(dx)) + .pi / 2
        if a < 0 { a += 2 * .pi }
        return arcs.first { $0.depth == depth && a >= $0.start && a < $0.end }
    }
}

// MARK: - Treemap

struct TreeRect {
    let node: FileNode?
    let parent: FileNode
    let rect: CGRect
    let depth: Int
    let hue: Double
    let size: Int64
    let count: Int
}

enum TreemapLayout {
    static func build(root: FileNode, in bounds: CGRect, logical: Bool) -> [TreeRect] {
        var out: [TreeRect] = []
        func layout(_ n: FileNode, _ r: CGRect, _ depth: Int, _ hue: Double?) {
            let total = Double(n.size(logical: logical))
            guard total > 0, r.width > 2, r.height > 2 else { return }
            let kids = Array(n.children.sorted { $0.size(logical: logical) > $1.size(logical: logical) }
                .filter { $0.size(logical: logical) > 0 }.prefix(depth == 1 ? 160 : 60))
            var values = kids.map { Double($0.size(logical: logical)) }
            let rest = total - values.reduce(0, +)
            let hasRest = rest > total * 0.002
            if hasRest { values.append(rest) }
            let rects = squarify(values, in: r)
            for (i, k) in kids.enumerated() {
                let rr = rects[i]
                guard rr.width >= 1, rr.height >= 1 else { continue }
                let h = hue ?? Palette.hue(forIndex: i)
                out.append(TreeRect(node: k, parent: n, rect: rr, depth: depth, hue: h, size: k.size(logical: logical),
                                    count: k.isFolder ? k.itemCount : 1))
                if depth < 4, k.isDirectory, !k.children.isEmpty, rr.width > 60, rr.height > 44 {
                    let inner = CGRect(x: rr.minX + 3, y: rr.minY + 18, width: rr.width - 6, height: rr.height - 21)
                    layout(k, inner, depth + 1, h)
                }
            }
            if hasRest, let last = rects.last {
                out.append(TreeRect(node: nil, parent: n, rect: last, depth: depth, hue: hue ?? 0, size: Int64(rest),
                                    count: Int(n.smallCount) + max(0, n.children.count - kids.count)))
            }
        }
        layout(root, bounds, 1, nil)
        return out
    }

    /// Squarified treemap (Bruls, Huizing, van Wijk). Values must be sorted descending.
    static func squarify(_ values: [Double], in rect: CGRect) -> [CGRect] {
        var result = Array(repeating: CGRect.zero, count: values.count)
        let total = values.reduce(0, +)
        guard total > 0, rect.width > 0, rect.height > 0 else { return result }
        let scale = Double(rect.width * rect.height) / total
        let areas = values.map { $0 * scale }
        var remaining = rect
        var i = 0
        func worst(_ sum: Double, _ maxA: Double, _ minA: Double, _ side: Double) -> Double {
            let s2 = side * side, sum2 = sum * sum
            return max(s2 * maxA / sum2, sum2 / (s2 * minA))
        }
        while i < areas.count {
            let side = Double(min(remaining.width, remaining.height))
            guard side > 0 else { break }
            var j = i + 1
            var sum = areas[i]
            var current = worst(sum, areas[i], areas[i], side)
            while j < areas.count {
                let next = worst(sum + areas[j], areas[i], areas[j], side)
                if next > current { break }
                sum += areas[j]; current = next; j += 1
            }
            let thickness = CGFloat(sum / side)
            if remaining.width >= remaining.height {
                var y = remaining.minY
                for k in i..<j {
                    let h = CGFloat(areas[k]) / thickness
                    result[k] = CGRect(x: remaining.minX, y: y, width: thickness, height: h)
                    y += h
                }
                remaining = CGRect(x: remaining.minX + thickness, y: remaining.minY, width: remaining.width - thickness, height: remaining.height)
            } else {
                var x = remaining.minX
                for k in i..<j {
                    let w = CGFloat(areas[k]) / thickness
                    result[k] = CGRect(x: x, y: remaining.minY, width: w, height: thickness)
                    x += w
                }
                remaining = CGRect(x: remaining.minX, y: remaining.minY + thickness, width: remaining.width, height: remaining.height - thickness)
            }
            i = j
        }
        return result
    }
}

struct TreemapChart: View {
    @Environment(AppModel.self) private var model
    let root: FileNode
    @Binding var hover: HoverInfo?

    var body: some View {
        GeometryReader { geo in
            let bounds = CGRect(origin: .zero, size: geo.size).insetBy(dx: 4, dy: 4)
            let _ = model.revision
            let rects = TreemapLayout.build(root: root, in: bounds, logical: model.logicalSizes)
            let selected = model.exploreSelection

            Canvas { ctx, _ in
                for t in rects {
                    let r = t.rect.insetBy(dx: 0.5, dy: 0.5)
                    let path = Path(roundedRect: r, cornerRadius: t.depth == 1 ? 4 : 2)
                    let isHover = hover.map { $0.node != nil ? $0.node === t.node : ($0.parent === t.parent && t.node == nil) } ?? false
                    ctx.fill(path, with: .color(color(t, highlighted: isHover)))
                    ctx.stroke(path, with: .color(Color.black.opacity(0.18)), lineWidth: 0.5)
                    if let n = t.node, n === selected { ctx.stroke(path, with: .color(.primary), lineWidth: 2) }
                    if r.width > 54 && r.height > 16 {
                        let label = "\(t.node?.name ?? t.count.formatted() + " smaller items")  \(model.bytes(t.size))"
                        let maxChars = Int(r.width / 6.2)
                        ctx.draw(Text(SunburstChart.short(label, max(4, maxChars)))
                                    .font(.system(size: t.depth == 1 ? 11 : 10, weight: t.depth == 1 ? .semibold : .regular))
                                    .foregroundStyle(.white),
                                 at: CGPoint(x: r.minX + 5, y: r.minY + 3), anchor: .topLeading)
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    hover = Self.hit(p, rects).map { HoverInfo(node: $0.node, parent: $0.parent, size: $0.size, count: $0.count) }
                case .ended:
                    hover = nil
                }
            }
            .onTapGesture { p in
                guard let t = Self.hit(p, rects) else { return }
                if let n = t.node {
                    if n.isDirectory && !n.children.isEmpty { model.explore(n) } else { model.exploreSelection = n }
                } else if t.parent !== root {
                    model.explore(t.parent)
                }
            }
            .contextMenu {
                if let n = hover?.node { NodeMenu(nodes: [n]) }
            }
        }
    }

    private func color(_ t: TreeRect, highlighted: Bool) -> Color {
        guard let n = t.node else { return Palette.small.opacity(highlighted ? 0.85 : 0.6) }
        if n.isItem { return n.category.color.opacity(highlighted ? 1 : 0.8) }
        return Palette.slice(hue: t.hue, depth: t.depth, highlighted: highlighted)
    }

    static func hit(_ p: CGPoint, _ rects: [TreeRect]) -> TreeRect? {
        rects.last { $0.rect.contains(p) }
    }
}
