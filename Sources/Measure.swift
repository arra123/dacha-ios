import SwiftUI

// MARK: - Размеры в сантиметрах

/// Целые сантиметры: миллиметры у лидара были бы ложной точностью.
func cm(_ meters: Double) -> String { String(Int((meters * 100).rounded())) }

struct SizeRow: Identifiable {
    let id: Int
    let name: String
    let value: String
}

enum Sizes {
    static func rows(_ items: [ItemBody]) -> [SizeRow] {
        var count: [String: Int] = [:]
        var out: [SizeRow] = []
        for item in items {
            let n = (count[item.name] ?? 0) + 1
            count[item.name] = n
            let g = item.geometry
            let value: String
            if item.kind == "box", let s = g.size, s.count == 3 {
                value = item.layer == "furniture"
                    ? "\(cm(s[0])) × \(cm(s[2])) × \(cm(s[1])) см"
                    : "\(cm(s[0])) × \(cm(s[1])) см"
            } else if item.kind == "line", let p = g.points, p.count > 1 {
                value = "\(cm(length(p))) см"
            } else if item.kind == "point" {
                value = item.name.hasSuffix("сложная форма") ? "размер не определён" : "отмечено вручную"
            } else { continue }
            out.append(SizeRow(id: out.count, name: "\(item.name) \(n)", value: value))
        }
        return out
    }

    static func length(_ points: [[Double]]) -> Double {
        zip(points, points.dropFirst()).reduce(0) { sum, pair in
            let d = zip(pair.0, pair.1).map { $0 - $1 }
            return sum + sqrt(d.reduce(0) { $0 + $1 * $1 })
        }
    }

    /// Текст, который придёт в «Прислать».
    static func text(_ title: String, _ items: [ItemBody]) -> String? {
        let rows = rows(items)
        guard !rows.isEmpty else { return nil }
        return (["\(title). Размеры лидара, не точный замер.", "Стены и проёмы: ширина × высота. Мебель: ширина × глубина × высота."]
            + rows.map { "\($0.name): \($0.value)" }).joined(separator: "\n")
    }
}

/// План сверху. Номер стены на плане совпадает с номером в списке.
struct FloorPlan: View {
    let items: [ItemBody]
    var compact = false

    private struct Segment {
        let a: CGPoint
        let b: CGPoint
        let length: Double
        let number: Int
    }

    private func segments(_ layer: String, turn: Double) -> [Segment] {
        items.filter { $0.kind == "box" && $0.layer == layer }.enumerated().compactMap { index, item in
            guard let p = item.geometry.position, let s = item.geometry.size, p.count == 3, s.count == 3 else { return nil }
            // ось X объекта после поворота вокруг вертикали: (cos, -sin) в плоскости XZ
            let yaw = item.geometry.yaw ?? 0
            let dx = cos(yaw) * s[0] / 2, dz = -sin(yaw) * s[0] / 2
            func turned(_ x: Double, _ z: Double) -> CGPoint {
                CGPoint(x: cos(turn) * x - sin(turn) * z, y: sin(turn) * x + cos(turn) * z)
            }
            return Segment(a: turned(p[0] - dx, p[2] - dz), b: turned(p[0] + dx, p[2] + dz), length: s[0], number: index + 1)
        }
    }

    var body: some View {
        let longest = items.filter { $0.kind == "box" && $0.layer == "walls" }
            .max { ($0.geometry.size?.first ?? 0) < ($1.geometry.size?.first ?? 0) }
        // самую длинную стену кладём горизонтально
        let turn = longest?.geometry.yaw ?? 0
        let walls = segments("walls", turn: turn)
        let gaps = segments("openings", turn: turn)
        Canvas { context, size in
            let points = (walls + gaps).flatMap { [$0.a, $0.b] }
            guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
                  let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return }
            let pad: CGFloat = compact ? 24 : 38
            let scale = min((size.width - pad * 2) / max(maxX - minX, 0.5), (size.height - pad * 2) / max(maxY - minY, 0.5))
            guard scale > 0 else { return }
            let middle = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
            func place(_ p: CGPoint) -> CGPoint {
                CGPoint(x: size.width / 2 + (p.x - middle.x) * scale, y: size.height / 2 + (p.y - middle.y) * scale)
            }
            func stroke(_ s: Segment, _ color: Color, _ width: CGFloat) {
                var path = Path()
                path.move(to: place(s.a))
                path.addLine(to: place(s.b))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
            }
            for s in walls { stroke(s, .primary, compact ? 3 : 5) }
            for s in gaps { stroke(s, .blue, compact ? 4 : 6) }
            for s in walls {
                let a = place(s.a), b = place(s.b)
                let m = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                let len = max(hypot(b.x - a.x, b.y - a.y), 1)
                var n = CGPoint(x: -(b.y - a.y) / len, y: (b.x - a.x) / len)
                // подпись снаружи комнаты
                if n.x * (m.x - size.width / 2) + n.y * (m.y - size.height / 2) < 0 { n = CGPoint(x: -n.x, y: -n.y) }
                let off: CGFloat = compact ? 13 : 20
                let label = compact ? cm(s.length) : "\(s.number): \(cm(s.length))"
                context.draw(Text(label).font(.system(size: compact ? 11 : 13, weight: .semibold)),
                             at: CGPoint(x: m.x + n.x * off, y: m.y + n.y * off))
            }
        }
        .accessibilityLabel("План комнаты, размеры в сантиметрах")
    }
}
