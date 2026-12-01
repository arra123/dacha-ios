import Foundation
import XCTest
@testable import Dacha

final class ShowPlanTests: XCTestCase {
    /// Ровная площадка side × side метров с шагом step, смотрит вверх.
    private func floor(_ side: Float = 1, step: Float = 0.02, y: Float = 0, down: Bool = false) -> ShowMesh {
        let n = Int((side / step).rounded())
        var mesh = ShowMesh()
        for z in 0...n { for x in 0...n { mesh.points.append(SIMD3<Float>(Float(x) * step, y, Float(z) * step)) } }
        for z in 0..<n {
            for x in 0..<n {
                let a = UInt32(z * (n + 1) + x), b = a + 1, c = a + UInt32(n + 1), d = c + 1
                mesh.faces += down ? [a, b, c, b, d, c] : [a, c, b, b, c, d]
            }
        }
        return mesh
    }

    private func item(_ d: Float?, raw: Int = 100, built: Int? = 100, at: TimeInterval = 0, loaded: Bool = true,
                      cost: Int = 100, kept: Bool = false) -> ShowItem {
        ShowItem(key: UUID(), kept: kept, distance: d, raw: raw, builtRaw: built, builtAt: at, loaded: loaded, cost: cost)
    }

    func testMove() {
        let m = ShowMove(x: SIMD3(0, 0, -1), y: SIMD3(0, 1, 0), z: SIMD3(1, 0, 0), t: SIMD3(5, 1, 2))
        let p = SIMD3<Float>(1, 2, 3), w = m.world(p)
        XCTAssertEqual(w, SIMD3<Float>(8, 3, 1))
        XCTAssertEqual(m.local(w), p)
        let box = ShowBox([SIMD3(0, 0, 0), SIMD3(1, 1, 1)])!
        XCTAssertEqual(box.distance(SIMD3(0.5, 0.5, 0.5)), 0)
        XCTAssertEqual(box.distance(SIMD3(3, 0.5, 0.5)), 2)
        XCTAssertEqual(box.moved(m).low, SIMD3<Float>(5, 1, 1))
        XCTAssertTrue(box.touches(ShowBox([SIMD3(1.1, 0, 0)])!, gap: 0.2))
        XCTAssertFalse(box.touches(ShowBox([SIMD3(1.3, 0, 0)])!, gap: 0.2))
        XCTAssertNil(ShowBox([]))
    }

    func testThinKeepsSurfaceAndEdge() {
        let source = floor(), thin = source.thinned(0.05)
        XCTAssertLessThan(thin.count, source.count / 4)
        XCTAssertGreaterThan(thin.count, 500)
        let area = (0..<thin.count).reduce(Float(0)) { sum, f in
            let n = thin.normal(f)
            XCTAssertGreaterThan(n.y, -0.0001, "треугольник перевернулся")
            return sum + n.y / 2
        }
        XCTAssertGreaterThan(area, 0.98)   // без щелей по краю
        XCTAssertLessThan(area, 1.001)
        // край не ушёл внутрь: только у углов площадки возможен сдвиг до размера кубика
        let box = ShowBox(thin.points)!
        XCTAssertLessThan(box.low.x, 0.0001)
        XCTAssertGreaterThan(box.high.z, 0.9999)
    }

    func testThinSurvivesBadData() {
        var mesh = floor(0.1)
        mesh.points[0] = SIMD3<Float>(.nan, 0, 0)
        mesh.points[1] = SIMD3<Float>(.infinity, 0, 0)
        mesh.points[2] = SIMD3<Float>(1e30, 0, 0)
        mesh.faces += [0, 1, 9999]
        let thin = mesh.thinned(0.03)
        XCTAssertTrue(thin.points.allSatisfy { $0.x.isFinite })
        XCTAssertTrue(thin.faces.allSatisfy { $0 < thin.points.count })
        XCTAssertEqual(ShowMesh().thinned(0.05), ShowMesh())
        XCTAssertEqual(ShowMesh().tiles().count, 0)
    }

    func testFacesLookOutside() {
        let up = floor(0.2), down = floor(0.2, down: true)
        let normals = [SIMD3<Float>](repeating: SIMD3(0, 1, 0), count: up.points.count)
        var mesh = up
        mesh.face(normals)
        XCTAssertEqual(mesh, up)
        mesh = down
        mesh.face(normals)
        XCTAssertGreaterThan(mesh.normal(0).y, 0)
        XCTAssertGreaterThan(mesh.normal(mesh.count - 1).y, 0)
        mesh = down
        mesh.face([SIMD3<Float>](repeating: SIMD3(0, 1, 0), count: down.count))   // нормали по треугольникам
        XCTAssertGreaterThan(mesh.normal(0).y, 0)
        mesh = down
        mesh.face([SIMD3(0, 1, 0)])
        XCTAssertEqual(mesh, down)
    }

    func testFitLimitsAndKeepsTiny() {
        let mesh = floor(2)
        XCTAssertLessThanOrEqual(mesh.fitted(0.05, limit: 1_500).count, 1_500)
        let tiny = ShowMesh(points: [SIMD3(0.01, 0, 0.01), SIMD3(0.01, 0, 0.02), SIMD3(0.02, 0, 0.01)], faces: [0, 1, 2])
        XCTAssertEqual(tiny.fitted(0.05, limit: 100), tiny)
    }

    func testTilesKeepEveryTriangle() {
        let mesh = floor(2, step: 0.1), tiles = mesh.tiles()
        XCTAssertEqual(tiles.reduce(0) { $0 + $1.count }, mesh.count)
        XCTAssertEqual(tiles.count, 4)
        for tile in tiles { XCTAssertEqual(tile.corners.count % 3, 0) }
        XCTAssertTrue(tiles.contains { abs($0.center.x - 0.5) < 0.1 && abs($0.center.z - 1.5) < 0.1 })
    }

    func testNewMeshReplacesOnlyWhatItCovers() {
        let old = floor(2, step: 0.1), same = ShowMove()
        let half = ShowCover(floor(1, step: 0.05, y: 0.02), same)
        let left = half.cut(old, same)!
        XCTAssertGreaterThan(left.count, old.count * 6 / 10)
        XCTAssertLessThan(left.count, old.count * 8 / 10)
        XCTAssertTrue(left.faces.allSatisfy { $0 < left.points.count })
        for f in 0..<left.count { XCTAssertTrue(left.center(f).x > 1 || left.center(f).z > 1) }
        XCTAssertNil(half.cut(left, same), "второй раз убирать нечего")
        XCTAssertEqual(ShowCover(floor(2.2, step: 0.05), same).cut(old, same)?.count, 0)
        // другая сторона тонкой стены и поверхность в полуметре остаются
        XCTAssertNil(ShowCover(floor(2, step: 0.05, y: 0.05, down: true), same).cut(old, same))
        XCTAssertNil(ShowCover(floor(2, step: 0.05, y: 0.5), same).cut(old, same))
        // положения якорей учитываются
        XCTAssertNil(half.cut(old, ShowMove(t: SIMD3(10, 0, 0))))
    }

    func testLevels() {
        XCTAssertEqual(ShowLevel.at(1, radius: 3.5, was: .hidden), .near)
        XCTAssertEqual(ShowLevel.at(2.5, radius: 3.5, was: .hidden), .middle)
        XCTAssertEqual(ShowLevel.at(3.4, radius: 3.5, was: .hidden), .far)
        XCTAssertEqual(ShowLevel.at(3.6, radius: 3.5, was: .hidden), .hidden)
        XCTAssertEqual(ShowLevel.at(3.6, radius: 3.5, was: .far), .far)
        XCTAssertEqual(ShowLevel.at(3.6, radius: 3.5, was: .near), .far)
        XCTAssertEqual(ShowLevel.at(3.7, radius: 3.5, was: .far), .hidden)
        XCTAssertEqual(ShowLevel.at(1.8, radius: 3.5, was: .near), .near)
        XCTAssertEqual(ShowLevel.at(1.8, radius: 3.5, was: .middle), .middle)
        XCTAssertEqual(ShowLevel.at(.nan, radius: 3.5, was: .near), .hidden)
    }

    func testWantedNearestFirstWithinBudget() {
        let near = item(0.5, loaded: false, cost: 70_000), middle = item(1, loaded: false, cost: 45_000)
        let far = item(2, loaded: false, cost: 10_000), beyond = item(4.5, loaded: false), unknown = item(nil)
        XCTAssertEqual(ShowPlan.wanted([far, beyond, middle, unknown, near], .full), [near.key, middle.key])
        XCTAssertEqual(ShowPlan.wanted([item(0.1, cost: 900_000)], .low).count, 1)   // ближний есть всегда
        // загруженное держим чуть дальше, чем загружаем
        XCTAssertEqual(ShowPlan.wanted([item(4.5, loaded: true)], .full).count, 1)
        XCTAssertEqual(ShowPlan.wanted([item(5, loaded: true)], .full).count, 0)
    }

    func testNextOrder() {
        func next(_ items: [ShowItem], _ now: TimeInterval, _ mode: ShowMode = .full) -> UUID? {
            ShowPlan.next(items, wanted: ShowPlan.wanted(items, mode), mode: mode, now: now)
        }
        let new = item(nil, built: nil, at: -1_000, loaded: false, cost: 0)
        let hidden = item(1, loaded: false), changed = item(0.5, raw: 200), same = item(0.2)
        XCTAssertEqual(next([same, changed, hidden, new], 10), new.key)
        XCTAssertEqual(next([same, changed, hidden], 10), hidden.key)
        XCTAssertEqual(next([same, changed], 10), changed.key)
        XCTAssertNil(next([same], 1_000))
        // не чаще раза в 1,2 с, при нагреве ещё реже
        XCTAssertNil(next([changed], 1.1))
        XCTAssertEqual(next([changed], 1.3), changed.key)
        XCTAssertNil(next([changed], 1.3, .light))
        // почти не изменился: ждёт втрое дольше
        let slight = item(0.5, raw: 1_010, built: 1_000)
        XCTAssertNil(next([slight], 3))
        XCTAssertEqual(next([slight], 4), slight.key)
        // далёкий не обновляем, но дальний давно ждущий обгоняет ближний
        XCTAssertNil(next([item(6, raw: 200, loaded: false)], 100))
        let waiting = item(3, raw: 200, at: 0), fresh = item(0, raw: 200, at: 28)
        XCTAssertEqual(next([fresh, waiting], 30), waiting.key)
        // пустой якорь и неудачная попытка не занимают очередь
        XCTAssertNil(next([item(nil, raw: 0, built: nil, loaded: false)], 100))
        XCTAssertNil(next([item(nil, built: nil, at: 99.5, loaded: false)], 100))
        XCTAssertNil(next([item(1, loaded: false, cost: 0)], 100))
        // сохранённый кусок перестраивается, только когда изменился
        var kept = item(1, raw: 0, built: 100, kept: true)
        XCTAssertNil(next([kept], 100))
        kept.dirty = true
        XCTAssertEqual(next([kept], 100), kept.key)
    }

    /// 60 якорей всё время меняются: каждый дожидается очереди, и ни один не обновляется чаще положенного.
    func testNobodyStarves() {
        for mode in [ShowMode.full, .light] {
            var items = (0..<60).map { item(Float($0 % 7) * 0.4, raw: 1_000, built: nil, loaded: false, cost: 500) }
            var builds: [UUID: [TimeInterval]] = [:]
            var now: TimeInterval = 0, n = 0
            while now < 120 {
                now += max(0.2, mode.gap)
                for i in items.indices { items[i].raw += 50 }
                let wanted = ShowPlan.wanted(items, mode)
                for i in items.indices where !wanted.contains(items[i].key) { items[i].loaded = false }
                guard let key = ShowPlan.next(items, wanted: wanted, mode: mode, now: now),
                      let i = items.firstIndex(where: { $0.key == key }) else { continue }
                if let last = builds[key]?.last { XCTAssertGreaterThanOrEqual(now - last, mode.interval) }
                builds[key, default: []].append(now)
                items[i].builtRaw = items[i].raw
                items[i].builtAt = now
                items[i].loaded = true
                n += 1
            }
            XCTAssertEqual(builds.count, 60)
            XCTAssertGreaterThan(builds.values.map(\.count).min() ?? 0, 2)
            XCTAssertLessThanOrEqual(items.filter(\.loaded).reduce(0) { $0 + $1.cost }, mode.loadLimit)
        }
    }

    func testVisibleBudget() {
        let tiles: [(distance: Float, count: Int, shown: Bool)] = [(3, 40, true), (1, 40, true), (2, 40, false), (2.1, 40, true)]
        XCTAssertEqual(ShowPlan.visible(tiles, limit: 100), [1, 3])
        XCTAssertEqual(ShowPlan.visible(tiles, limit: 160), [0, 1, 2, 3])
        XCTAssertEqual(ShowPlan.visible([(1, 500, false)], limit: 100), [0])
        XCTAssertEqual(ShowPlan.visible([], limit: 100), [])
    }

    func testForgetFarthest() {
        let a = UUID(), b = UUID(), c = UUID()
        XCTAssertEqual(ShowPlan.forget([(a, 9, 50), (b, 1, 50), (c, 5, 50)], limit: 100), [a])
        XCTAssertEqual(ShowPlan.forget([(a, 9, 50), (b, 1, 50)], limit: 100), [])
    }

    func testPace() {
        var pace = ShowPace()
        let plenty = 3_000_000_000
        pace.update(heat: 1, free: plenty, now: 0)
        XCTAssertEqual(pace.mode, .full)
        pace.update(heat: 0, free: 0, now: 1)   // память неизвестна
        XCTAssertEqual(pace.mode, .full)
        pace.update(heat: 2, free: plenty, now: 2)
        XCTAssertEqual(pace.mode, .light)
        pace.update(heat: 3, free: plenty, now: 3)
        XCTAssertEqual(pace.mode, .low)
        // назад по одному шагу и не раньше чем через 15 секунд
        pace.update(heat: 0, free: plenty, now: 4)
        pace.update(heat: 0, free: plenty, now: 18)
        XCTAssertEqual(pace.mode, .low)
        pace.update(heat: 0, free: plenty, now: 19)
        XCTAssertEqual(pace.mode, .light)
        pace.update(heat: 2, free: plenty, now: 30)   // снова нагрелся: отсчёт заново
        pace.update(heat: 0, free: plenty, now: 35)
        pace.update(heat: 0, free: plenty, now: 49)
        XCTAssertEqual(pace.mode, .light)
        pace.update(heat: 0, free: plenty, now: 50)
        XCTAssertEqual(pace.mode, .full)
        pace.update(heat: 0, free: 1_000_000_000, now: 51)
        XCTAssertEqual(pace.mode, .light)
        pace.update(heat: 0, free: 400_000_000, now: 52)
        XCTAssertEqual(pace.mode, .low)
        // предупреждение о памяти действует минуту
        var warned = ShowPace()
        warned.memoryWarning(0)
        warned.update(heat: 0, free: plenty, now: 1)
        XCTAssertEqual(warned.mode, .low)
        warned.update(heat: 0, free: plenty, now: 59)
        warned.update(heat: 0, free: plenty, now: 60)
        warned.update(heat: 0, free: plenty, now: 75)
        XCTAssertEqual(warned.mode, .light)
        var slow = ShowPace()
        slow.slow(0)
        slow.update(heat: 0, free: plenty, now: 1)
        XCTAssertEqual(slow.mode, .light)
    }

    func testModesGetLighter() {
        for (a, b) in [(ShowMode.full, ShowMode.light), (.light, .low)] {
            XCTAssertGreaterThan(a.radius, b.radius)
            XCTAssertLessThan(a.cell, b.cell)
            XCTAssertLessThan(a.interval, b.interval)
            XCTAssertLessThan(a.gap, b.gap)
            XCTAssertGreaterThan(a.limit, b.limit)
        }
    }

    func testPaint() {
        let c = ShowPaint.corners
        let middle = (c[0] + c[1] + c[2]) / 3
        XCTAssertEqual(ShowPaint.value(middle.x, middle.y), ShowPaint.fill, accuracy: 0.001)
        for (a, b) in [(0, 1), (1, 2), (2, 0)] {
            let p = (c[a] + c[b]) / 2
            XCTAssertEqual(ShowPaint.value(p.x, p.y), ShowPaint.edge, accuracy: 0.001)
        }
        let pixels = ShowPaint.pixels(), n = ShowPaint.size
        XCTAssertEqual(pixels.count, n * n * 4)
        // если картинку перевернуть, рисунок не изменится
        for y in 0..<n { for x in 0..<n { XCTAssertEqual(Int(pixels[(y * n + x) * 4]), Int(pixels[((n - 1 - y) * n + x) * 4]), accuracy: 1) } }
        XCTAssertTrue(c.allSatisfy { $0.x > 0.01 && $0.x < 0.99 && $0.y > 0.01 && $0.y < 0.99 })
    }

    /// Большой якорь (45 тыс. треугольников): обработка в фоне должна занимать доли секунды.
    func testBigAnchorIsFast() {
        let mesh = floor(3), start = Date()
        let fine = mesh.fitted(0.05, limit: ShowMode.full.anchorLimit)
        let cover = ShowCover(fine, ShowMove())
        _ = cover.cut(fine.thinned(ShowPlan.keepCell), ShowMove())
        XCTAssertLessThanOrEqual(fine.count, ShowMode.full.anchorLimit)
        XCTAssertGreaterThan(fine.tiles().count, 8)
        let took = Date().timeIntervalSince(start)
        print("большой якорь: \(mesh.count) → \(fine.count), \(Int(took * 1000)) мс")
        XCTAssertLessThan(took, 5)   // с запасом на сборку без оптимизации
    }
}
