import Foundation
import simd

/// Расстояния внутри снятой комнаты. Всё в метрах, округляем только при показе.
enum Distances {
    struct Solid {
        let corners: [SIMD2<Double>]   // вид сверху: x, z
        let bottom: Double
        let top: Double
        var center: SIMD2<Double> { corners.reduce(SIMD2(0, 0), +) / Double(corners.count) }
    }

    static func solid(_ item: ItemBody) -> Solid? {
        guard let p = item.geometry.position, p.count == 3 else { return nil }
        if item.kind == "point" { return Solid(corners: [SIMD2(p[0], p[2])], bottom: p[1], top: p[1]) }
        guard item.kind == "box", let s = item.geometry.size, s.count == 3 else { return nil }
        let yaw = item.geometry.yaw ?? 0
        // лидар видит поверхность стены, а её толщина условная: в расстояниях стены и проёмы плоские
        let depth = item.layer == "walls" || item.layer == "openings" ? 0 : s[2]
        let corners = [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)].map { (a, b) -> SIMD2<Double> in
            let x = a * s[0] / 2, z = b * depth / 2
            return SIMD2(p[0] + cos(yaw) * x + sin(yaw) * z, p[2] - sin(yaw) * x + cos(yaw) * z)
        }
        return Solid(corners: corners, bottom: p[1], top: p[1] + s[1])
    }

    /// Пол и потолок. Ровные, если у всех стен отличаются меньше чем на 10 см. Иначе одной высоты для комнаты нет.
    static func levels(_ items: [ItemBody]) -> (floor: Double?, ceiling: Double?) {
        let walls = items.filter { $0.layer == "walls" && $0.kind == "box" }.compactMap { solid($0) }
        guard let floor = walls.map(\.bottom).min(), let low = walls.map(\.bottom).max(),
              let top = walls.map(\.top).min(), let ceiling = walls.map(\.top).max() else { return (nil, nil) }
        let sloped = items.contains { $0.name == "Стена: сложная форма" }
        return (low - floor < 0.1 ? floor : nil, ceiling - top < 0.1 && !sloped ? ceiling : nil)
    }

    /// С какой стороны стены комната: 1 по нормали (sin yaw, cos yaw), -1 против, nil если контур не замкнут.
    /// Луч наружу пересекает чётное число стен, внутрь нечётное. Несколько лучей спасают от щелей в углах.
    static func inner(_ wall: ItemBody, _ walls: [ItemBody]) -> Double? {
        guard let p = wall.geometry.position, p.count == 3 else { return nil }
        let yaw = wall.geometry.yaw ?? 0
        let normal = SIMD2(sin(yaw), cos(yaw)), along = SIMD2(cos(yaw), -sin(yaw))
        let segments = walls.compactMap { solid($0) }.filter { $0.corners.count == 4 }.map { ($0.corners[0], $0.corners[1]) }
        func votes(_ side: Double) -> Int {
            [-0.61, -0.29, 0.013, 0.31, 0.63].reduce(0) { sum, turn in
                let from = SIMD2(p[0], p[2]) + normal * side * 0.03
                let to = from + (normal * side * cos(turn) + along * sin(turn)) * 100
                let hits = segments.filter { cross(from, to, $0.0, $0.1) }.count
                return sum + (hits % 2 == 1 ? 1 : 0)
            }
        }
        let front = votes(1), back = votes(-1)
        if front >= 4, back <= 1 { return 1 }
        if back >= 4, front <= 1 { return -1 }
        return nil
    }

    private static func edge(_ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let d = b - a, l = simd_length_squared(d)
        let t = l > 0 ? min(1, max(0, simd_dot(p - a, d) / l)) : 0
        return simd_distance(p, a + d * t)
    }

    private static func contains(_ poly: [SIMD2<Double>], _ p: SIMD2<Double>) -> Bool {
        guard poly.count > 2 else { return false }
        var inside = false
        var j = poly.count - 1
        for i in poly.indices {
            let a = poly[i], b = poly[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    private static func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, _ d: SIMD2<Double>) -> Bool {
        func side(_ p: SIMD2<Double>, _ q: SIMD2<Double>, _ r: SIMD2<Double>) -> Double {
            (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
        }
        return side(a, b, c) * side(a, b, d) < 0 && side(c, d, a) * side(c, d, b) < 0
    }

    /// Зазор между предметами на виде сверху, от края до края.
    static func gap(_ a: Solid, _ b: Solid) -> Double {
        func edges(_ s: Solid) -> [(SIMD2<Double>, SIMD2<Double>)] {
            s.corners.indices.map { (s.corners[$0], s.corners[($0 + 1) % s.corners.count]) }
        }
        if contains(a.corners, b.center) || contains(b.corners, a.center) { return 0 }
        var best = Double.infinity
        for (p, q) in edges(a) {
            for (r, s) in edges(b) {
                if cross(p, q, r, s) { return 0 }
                best = min(best, edge(p, r, s), edge(r, p, q))
            }
        }
        return best
    }

    static func between(_ a: ItemBody, _ b: ItemBody) -> [SizeRow] {
        guard let x = solid(a), let y = solid(b) else { return [] }
        let across = gap(x, y), up = max(0, max(x.bottom - y.top, y.bottom - x.top))
        return rows([("По горизонтали", across), ("По высоте", up), ("Напрямую", hypot(across, up))])
    }

    private static func rows(_ list: [(String, Double)]) -> [SizeRow] {
        list.enumerated().map { SizeRow(id: $0.offset, name: $0.element.0, value: "\(cm($0.element.1)) см") }
    }

    /// Точка внутри комнаты: большинство лучей пересекает нечётное число стен. Без замкнутого контура внутри ничего нет.
    static func inside(_ p: SIMD2<Double>, _ walls: [ItemBody]) -> Bool {
        let segments = walls.compactMap { solid($0) }.filter { $0.corners.count == 4 }.map { ($0.corners[0], $0.corners[1]) }
        let votes = [0.17, 1.43, 2.61, 3.87, 5.29].filter { a in
            let to = p + SIMD2(cos(a), sin(a)) * 100
            return segments.filter { cross(p, to, $0.0, $0.1) }.count % 2 == 1
        }
        return votes.count >= 4
    }

    /// До углов стены, на которой висит розетка или стоит окно. Лево и право: если смотреть на стену изнутри.
    static func alongWall(_ target: Solid, _ wall: ItemBody, inner: Double) -> (left: Double, right: Double)? {
        guard let p = wall.geometry.position, let s = wall.geometry.size, p.count == 3, s.count == 3 else { return nil }
        let yaw = wall.geometry.yaw ?? 0
        let middle = SIMD2(p[0], p[2])
        let along = SIMD2(cos(yaw), -sin(yaw))
        let normal = SIMD2(sin(yaw), cos(yaw))
        // смотрим на стену из комнаты, справа от взгляда (x, z) находится (-z, x)
        let look = normal * -inner
        let right = SIMD2(-look.y, look.x)
        let axis = simd_dot(along, right) >= 0 ? along : -along
        let places = target.corners.map { simd_dot($0 - middle, axis) }
        guard let low = places.min(), let high = places.max() else { return nil }
        return (max(0, low + s[0] / 2), max(0, s[0] / 2 - high))
    }

    static func about(_ index: Int, _ items: [ItemBody]) -> [SizeRow] {
        guard items.indices.contains(index), let me = solid(items[index]) else { return [] }
        let item = items[index]
        var list: [(String, Double)] = []
        if item.kind == "box", let s = item.geometry.size, s.count == 3 {
            list += [("Ширина", s[0]), ("Высота", s[1])]
            if item.layer == "furniture" { list.append(("Глубина", s[2])) }
        }
        guard item.layer != "walls" else { return rows(list) }

        // номера стен такие же, как на плане
        let walls = items.filter { $0.kind == "box" && $0.layer == "walls" }
        // у угла окно касается двух стен сразу: своя та, вдоль которой оно стоит
        func skew(_ wall: ItemBody) -> Double {
            item.layer == "openings" ? 1 - abs(cos((wall.geometry.yaw ?? 0) - (item.geometry.yaw ?? 0))) : 0
        }
        let gaps = walls.enumerated().compactMap { n, wall in
            solid(wall).map { (number: n + 1, wall: wall, body: $0, gap: gap(me, $0)) }
        }.sorted { $0.gap + skew($0.wall) < $1.gap + skew($1.wall) }

        let level = levels(items), point = item.kind == "point"
        if let floor = level.floor {
            list.append((point ? "От пола" : "От пола до низа", max(0, me.bottom - floor)))
        } else if let near = gaps.first {
            list.append(("От пола у стены \(near.number)", max(0, me.bottom - near.body.bottom)))
        }
        if let ceiling = level.ceiling {
            list.append((point ? "До потолка" : "От верха до потолка", max(0, ceiling - me.top)))
        }
        if item.layer != "furniture", let near = gaps.first, near.gap < 0.15 {
            if let inner = inner(near.wall, walls), let side = alongWall(me, near.wall, inner: inner) {
                list += [("До левого угла", side.left), ("До правого угла", side.right)]
            } else if let side = alongWall(me, near.wall, inner: 1) {
                // контур не замкнут: где лево, неизвестно, поэтому не придумываем
                list += [("До ближнего угла", min(side.left, side.right)), ("До дальнего угла", max(side.left, side.right))]
            }
        } else {
            list += gaps.prefix(3).map { ("До стены \($0.number)", $0.gap) }
        }
        return rows(list)
    }
}
