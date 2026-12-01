import Foundation

// Расчёты для показа снятой сетки: что обновлять, насколько подробно и сколько держать.
// Здесь нет ARKit и RealityKit, поэтому всё проверяется тестами без телефона.

/// Поворот и сдвиг якоря. Масштаба у якорей ARKit нет.
struct ShowMove: Equatable, Sendable {
    var x = SIMD3<Float>(1, 0, 0), y = SIMD3<Float>(0, 1, 0), z = SIMD3<Float>(0, 0, 1), t = SIMD3<Float>(0, 0, 0)

    func turn(_ p: SIMD3<Float>) -> SIMD3<Float> { x * p.x + y * p.y + z * p.z }
    func world(_ p: SIMD3<Float>) -> SIMD3<Float> { turn(p) + t }
    func local(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let d = p - t
        return SIMD3<Float>((d * x).sum(), (d * y).sum(), (d * z).sum())
    }
}

struct ShowBox: Equatable, Sendable {
    var low: SIMD3<Float>, high: SIMD3<Float>

    init?(_ points: [SIMD3<Float>]) {
        guard let first = points.first else { return nil }
        low = first
        high = first
        for p in points {
            low = pointwiseMin(low, p)
            high = pointwiseMax(high, p)
        }
    }

    func distance(_ p: SIMD3<Float>) -> Float {
        let d = pointwiseMax(pointwiseMax(low - p, p - high), SIMD3<Float>(0, 0, 0))
        return (d * d).sum().squareRoot()
    }

    func moved(_ m: ShowMove) -> ShowBox {
        let corners = (0..<8).map { n in
            m.world(SIMD3<Float>(n & 1 == 0 ? low.x : high.x, n & 2 == 0 ? low.y : high.y, n & 4 == 0 ? low.z : high.z))
        }
        return ShowBox(corners) ?? self
    }

    func touches(_ b: ShowBox, gap: Float) -> Bool {
        for i in 0..<3 where low[i] > b.high[i] + gap || b.low[i] > high[i] + gap { return false }
        return true
    }
}

struct ShowMesh: Equatable, Sendable {
    var points: [SIMD3<Float>] = []
    var faces: [UInt32] = []   // по три номера вершины
    var count: Int { faces.count / 3 }

    /// Номер кубика со стороной side. nil: координата испорчена или слишком далеко (такое число нельзя превратить в целое).
    static func cube(_ p: SIMD3<Float>, _ side: Float) -> SIMD3<Int32>? {
        let c = p / side
        guard abs(c.x) < 1_000_000, abs(c.y) < 1_000_000, abs(c.z) < 1_000_000 else { return nil }   // «не число» тоже не пройдёт
        return SIMD3<Int32>(Int32(c.x.rounded(.down)), Int32(c.y.rounded(.down)), Int32(c.z.rounded(.down)))
    }

    /// Вершины одного кубика сливаем в одну, схлопнувшиеся треугольники убираем.
    /// Край не сжимаем внутрь: иначе между соседними якорями появились бы «неснятые» щели.
    func thinned(_ side: Float) -> ShowMesh {
        // У внутренней вершины каждый сосед встречается раз «следующим» и раз «предыдущим», сумма равна нулю. У краевой не равна.
        var balance = [Int](repeating: 0, count: points.count)
        for f in 0..<count {
            let a = Int(faces[f * 3]), b = Int(faces[f * 3 + 1]), c = Int(faces[f * 3 + 2])
            guard a < points.count, b < points.count, c < points.count else { continue }
            balance[a] += b - c
            balance[b] += c - a
            balance[c] += a - b
        }
        var index: [SIMD3<Int32>: Int] = [:]
        var to = [Int](repeating: -1, count: points.count)
        var sums: [SIMD3<Float>] = [], edgeSums: [SIMD3<Float>] = [], counts: [Float] = [], edgeCounts: [Float] = []
        for (i, p) in points.enumerated() {
            guard let key = Self.cube(p, side) else { continue }
            let n: Int
            if let found = index[key] { n = found } else {
                n = sums.count
                index[key] = n
                sums.append(SIMD3<Float>(0, 0, 0))
                edgeSums.append(SIMD3<Float>(0, 0, 0))
                counts.append(0)
                edgeCounts.append(0)
            }
            to[i] = n
            sums[n] += p
            counts[n] += 1
            if balance[i] != 0 {
                edgeSums[n] += p
                edgeCounts[n] += 1
            }
        }
        var out = ShowMesh()
        out.points = sums.indices.map { edgeCounts[$0] > 0 ? edgeSums[$0] / edgeCounts[$0] : sums[$0] / counts[$0] }
        out.faces.reserveCapacity(faces.count / 2)
        for f in 0..<count {
            let i = Int(faces[f * 3]), j = Int(faces[f * 3 + 1]), k = Int(faces[f * 3 + 2])
            guard i < points.count, j < points.count, k < points.count else { continue }
            let a = to[i], b = to[j], c = to[k]
            guard a >= 0, b >= 0, c >= 0, a != b, b != c, a != c else { continue }
            out.faces.append(UInt32(a))
            out.faces.append(UInt32(b))
            out.faces.append(UInt32(c))
        }
        return out
    }

    /// Прореживает сильнее, пока треугольников не станет мало. Больше трёх раз не пробует.
    func fitted(_ side: Float, limit: Int) -> ShowMesh {
        var out = thinned(side)
        for step: Float in [1.6, 2.6] where out.count > limit { out = thinned(side * step) }
        return out.count > 0 ? out : self   // поверхность меньше кубика не должна пропасть
    }

    /// Делит по метровым кубикам: так дальняя часть большого якоря бледнеет отдельно от ближней.
    func tiles(_ side: Float = 1) -> [ShowTile] {
        var found: [SIMD3<Int32>: ShowTile] = [:]
        for f in 0..<count {
            let a = points[Int(faces[f * 3])], b = points[Int(faces[f * 3 + 1])], c = points[Int(faces[f * 3 + 2])]
            guard let key = Self.cube((a + b + c) / 3, side) else { continue }
            found[key, default: ShowTile()].corners.append(contentsOf: [a, b, c])
        }
        return found.values.map { tile in
            var tile = tile
            if let box = ShowBox(tile.corners) { tile.center = (box.low + box.high) / 2 }
            return tile
        }
    }

    /// Обратная сторона треугольника не рисуется, поэтому порядок вершин сверяем с нормалями ARKit: они смотрят наружу.
    /// Нормали бывают для вершин или для треугольников, не подошло ни то ни другое: оставляем как есть.
    mutating func face(_ normals: [SIMD3<Float>]) {
        let forPoints = normals.count == points.count
        guard forPoints || normals.count == count else { return }
        var votes = 0
        for f in stride(from: 0, to: count, by: max(1, count / 500)) {
            let side = (normal(f) * normals[forPoints ? Int(faces[f * 3]) : f]).sum()
            if side > 0 { votes += 1 } else if side < 0 { votes -= 1 }
        }
        guard votes < 0 else { return }
        for f in 0..<count { faces.swapAt(f * 3 + 1, f * 3 + 2) }
    }

    func normal(_ f: Int) -> SIMD3<Float> {
        let a = points[Int(faces[f * 3])], u = points[Int(faces[f * 3 + 1])] - a, v = points[Int(faces[f * 3 + 2])] - a
        return SIMD3<Float>(u.y * v.z - u.z * v.y, u.z * v.x - u.x * v.z, u.x * v.y - u.y * v.x)
    }

    func center(_ f: Int) -> SIMD3<Float> {
        (points[Int(faces[f * 3])] + points[Int(faces[f * 3 + 1])] + points[Int(faces[f * 3 + 2])]) / 3
    }
}

/// Кусок для показа. У треугольников нет общих вершин, иначе рёбра на них не нарисовать.
struct ShowTile: Sendable {
    var center = SIMD3<Float>(0, 0, 0)
    var corners: [SIMD3<Float>] = []
    var count: Int { corners.count / 3 }
}

/// Где уже есть новая сетка и какой стороной она повёрнута. Нужно, чтобы убрать под ней старую.
struct ShowCover: Sendable {
    static let side: Float = 0.1
    private var sides: [SIMD3<Int32>: SIMD3<Float>] = [:]

    init(_ mesh: ShowMesh, _ move: ShowMove) {
        for f in 0..<mesh.count {
            let normal = move.turn(mesh.normal(f))
            let spots = (0..<3).map { mesh.points[Int(mesh.faces[f * 3 + $0])] } + [mesh.center(f)]
            for p in spots {
                if let key = ShowMesh.cube(move.world(p), Self.side) { sides[key, default: SIMD3<Float>(0, 0, 0)] += normal }
            }
        }
    }

    /// Рядом (до 5–15 см) есть новая поверхность, повёрнутая туда же. Другая сторона тонкой стены не считается.
    func has(_ p: SIMD3<Float>, _ normal: SIMD3<Float>) -> Bool {
        for n in 0..<8 {
            let h = Self.side / 2
            let near = p + SIMD3<Float>(n & 1 == 0 ? -h : h, n & 2 == 0 ? -h : h, n & 4 == 0 ? -h : h)
            if let key = ShowMesh.cube(near, Self.side), let side = sides[key], (side * normal).sum() > 0 { return true }
        }
        return false
    }

    /// Старая сетка без того, что накрыто новой. nil: убирать нечего.
    func cut(_ mesh: ShowMesh, _ move: ShowMove) -> ShowMesh? {
        let left = (0..<mesh.count).filter { !has(move.world(mesh.center($0)), move.turn(mesh.normal($0))) }
        guard left.count < mesh.count else { return nil }
        var out = ShowMesh(), to: [UInt32: UInt32] = [:]
        for f in left {
            for k in 0..<3 {
                let i = mesh.faces[f * 3 + k]
                if to[i] == nil {
                    to[i] = UInt32(out.points.count)
                    out.points.append(mesh.points[Int(i)])
                }
                out.faces.append(to[i]!)
            }
        }
        return out
    }
}

// MARK: - Сколько показывать

enum ShowMode: Int, Sendable {
    case full, light, low

    /// Дальше этого (до середины метрового куска) сетка не рисуется.
    var radius: Float { [3.5, 2.8, 2][rawValue] }
    /// Сторона кубика при прореживании: примерно такой же будет сторона треугольника.
    var cell: Float { [0.05, 0.08, 0.12][rawValue] }
    /// Один и тот же якорь перестраиваем не чаще.
    var interval: TimeInterval { [1.2, 2.5, 5][rawValue] }
    /// Пауза между якорями. Одновременно строится только один.
    var gap: TimeInterval { [0.2, 0.4, 1][rawValue] }
    /// Столько треугольников рисуем на экране. В памяти видеокарты держим не больше чем вдвое больше.
    var limit: Int { [60_000, 25_000, 10_000][rawValue] }
    var loadLimit: Int { limit * 2 }
    var anchorLimit: Int { limit / 8 }
}

/// Выбирает, насколько подробно показывать. Упрощает сразу, возвращает подробный показ не раньше чем через 15 секунд.
struct ShowPace {
    private(set) var mode = ShowMode.full
    private var betterSince: TimeInterval?
    private var lowUntil: TimeInterval = 0
    private var lightUntil: TimeInterval = 0

    mutating func memoryWarning(_ now: TimeInterval) { lowUntil = now + 60 }
    /// Телефон не успевает: сетка строится долго или экран тормозит.
    mutating func slow(_ now: TimeInterval) { lightUntil = now + 60 }

    /// heat: 0 норма … 3 перегрев. free: свободная память в байтах, 0 значит «неизвестно».
    mutating func update(heat: Int, free: Int, now: TimeInterval) {
        let want: ShowMode
        if heat >= 3 || (free > 0 && free < 450_000_000) || now < lowUntil { want = .low }
        else if heat == 2 || (free > 0 && free < 1_100_000_000) || now < lightUntil { want = .light }
        else { want = .full }
        if want.rawValue >= mode.rawValue {
            mode = want
            betterSince = nil
        } else if let since = betterSince {
            guard now - since >= 15 else { return }
            mode = ShowMode(rawValue: mode.rawValue - 1) ?? .full   // по одному шагу
            betterSince = now
        } else { betterSince = now }
    }
}

enum ShowLevel: Int, Sendable {
    case near, middle, far, hidden

    var opacity: Float { [1, 0.6, 0.3, 0][rawValue] }

    /// Запас 15 см, чтобы кусок на границе не мигал.
    static func at(_ distance: Float, radius: Float, was: ShowLevel) -> ShowLevel {
        for (n, part) in ([0.5, 0.77, 1] as [Float]).enumerated() where distance <= radius * part + (was.rawValue <= n ? 0.15 : 0) {
            return ShowLevel(rawValue: n) ?? .hidden
        }
        return .hidden
    }
}

/// Что известно о якоре или о сохранённом куске, чтобы решить, браться ли за него.
struct ShowItem {
    var key: UUID
    var kept = false              // остался от сетки до сброса
    var distance: Float?          // nil: ещё не читали, где он
    var raw = 0                   // треугольников у ARKit сейчас
    var builtRaw: Int?            // столько было, когда строили
    var builtAt: TimeInterval = -1_000
    var loaded = false
    var dirty = false             // сохранённый кусок изменился
    var cost = 0                  // треугольников в показе
}

enum ShowPlan {
    /// Что держать в памяти видеокарты: сначала ближнее. У загруженного есть запас, чтобы не загружать и выгружать его по кругу.
    static func wanted(_ items: [ShowItem], _ mode: ShowMode) -> Set<UUID> {
        let near = items.compactMap { item -> (key: UUID, rank: Float, cost: Int)? in
            guard let d = item.distance, d <= mode.radius + (item.loaded ? 1.4 : 0.6) else { return nil }
            return (item.key, item.loaded ? d * 0.9 - 0.1 : d, item.cost)
        }.sorted { $0.rank < $1.rank }
        var out: Set<UUID> = [], total = 0
        for item in near {
            guard out.isEmpty || total + item.cost <= mode.loadLimit else { break }
            total += item.cost
            out.insert(item.key)
        }
        return out
    }

    /// Следующий якорь. Сначала новые: неснятым не должно казаться то, что уже снято. Потом те, что дольше ждут и ближе.
    static func next(_ items: [ShowItem], wanted: Set<UUID>, mode: ShowMode, now: TimeInterval) -> UUID? {
        var best: (key: UUID, score: Double)?
        for item in items {
            let wait = now - item.builtAt, changed = !item.kept && item.builtRaw != item.raw
            guard wait >= mode.interval else { continue }
            let score: Double
            if item.distance == nil {
                guard changed, item.raw > 0 else { continue }
                score = 1_000
            } else if !wanted.contains(item.key) {
                continue
            } else if !item.loaded {
                guard changed || item.dirty || item.cost > 0 else { continue }   // показывать нечего
                score = 500 - Double(item.distance ?? 0)
            } else if changed || item.dirty {
                // изменилось меньше 3%: на глаз не видно, можно подождать
                let small = changed && !item.dirty && abs(item.raw - (item.builtRaw ?? 0)) * 33 < item.raw
                guard wait >= mode.interval * (small ? 3 : 1) else { continue }
                score = min(400, wait / (1 + Double(item.distance ?? 0)))
            } else { continue }
            if best == nil || score > best!.score { best = (item.key, score) }
        }
        return best?.key
    }

    /// Номера кусков, которые рисуем: ближние, пока хватает предела. Показанным небольшая фора, чтобы не мигали.
    static func visible(_ tiles: [(distance: Float, count: Int, shown: Bool)], limit: Int) -> Set<Int> {
        let order = tiles.indices.sorted {
            (tiles[$0].distance - (tiles[$0].shown ? 0.2 : 0), $0) < (tiles[$1].distance - (tiles[$1].shown ? 0.2 : 0), $1)
        }
        var out: Set<Int> = [], total = 0
        for n in order {
            guard out.isEmpty || total + tiles[n].count <= limit else { break }
            total += tiles[n].count
            out.insert(n)
        }
        return out
    }

    /// Сторона кубика у сетки, которую храним на случай сброса.
    static let keepCell: Float = 0.12
    /// Около 20 байт на треугольник, всего до 6 МБ.
    static let keepLimit = 300_000

    /// Что из сохранённого забыть, если не помещается: самое дальнее.
    static func forget(_ kept: [(key: UUID, distance: Float, count: Int)], limit: Int = keepLimit) -> [UUID] {
        var total = 0
        return kept.sorted { $0.distance < $1.distance }.filter { item in
            total += item.count
            return total > limit
        }.map(\.key)
    }
}

// MARK: - Рисунок треугольника

/// Картинка прозрачности: середина треугольника полупрозрачная, края плотные. Линия получается толще одного пикселя
/// и одинаково работает на iOS 17 и новее, а вдали сама сглаживается.
enum ShowPaint {
    static let size = 128
    static let fill: Float = 0.2, edge: Float = 0.95
    private static let width: Float = 0.065   // доля высоты треугольника
    private static let shrink: Float = 0.92   // отступ от края картинки

    /// Рисунок одинаковый сверху вниз и снизу вверх: неважно, переворачивает ли RealityKit картинку.
    static let corners: [SIMD2<Float>] = [SIMD2<Float>(0, 0), SIMD2<Float>(0, 1), SIMD2<Float>(1, 0.5)].map { c in
        let middle = SIMD2<Float>(1 / 3, 0.5)
        return middle + (c - middle) * shrink
    }

    static func value(_ u: Float, _ v: Float) -> Float {
        let parts = [1 - u / 2 - v, v - u / 2, u].map { ($0 - (1 - shrink) / 3) / shrink }
        let inside = min(parts[0], parts[1], parts[2])
        let soft = min(1, max(0, (inside - width) / 0.02))
        return edge + (fill - edge) * soft
    }

    static func pixels() -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let v = UInt8(value((Float(x) + 0.5) / Float(size), (Float(y) + 0.5) / Float(size)) * 255)
                out.append(contentsOf: [v, v, v, 255])
            }
        }
        return out
    }
}
