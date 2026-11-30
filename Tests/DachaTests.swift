import SceneKit
import AVFoundation
import XCTest
import simd
@testable import Dacha

final class DachaTests: XCTestCase {
    private let items = Demo.room.lines

    private func rows(_ name: String) -> [String: String] {
        let index = items.firstIndex { $0.name == name }!
        return Dictionary(uniqueKeysWithValues: Distances.about(index, items).map { ($0.name, $0.value) })
    }

    func testSocket() {
        let r = rows("Розетка")   // x -1.5, высота 0.95, стена от -2 до 2
        XCTAssertEqual(r["От пола"], "95 см")
        XCTAssertEqual(r["До потолка"], "165 см")
        XCTAssertEqual(r["До левого угла"], "50 см")
        XCTAssertEqual(r["До правого угла"], "350 см")
    }

    func testWindow() {
        let r = rows("Окно")   // ширина 1.2, центр 0.4
        XCTAssertEqual(r["От пола до низа"], "90 см")
        XCTAssertEqual(r["От верха до потолка"], "40 см")
        XCTAssertEqual(r["До левого угла"], "180 см")
        XCTAssertEqual(r["До правого угла"], "100 см")
    }

    func testDoorOnTurnedWall() {
        let r = rows("Дверь")   // стена x = 2, смотрим на +X: справа +Z. Дверь от 0.1 до 0.9
        XCTAssertEqual(r["До левого угла"], "160 см")
        XCTAssertEqual(r["До правого угла"], "60 см")
    }

    func testBetween() {
        let table = items.first { $0.name == "Стол" }!, wardrobe = items.first { $0.name == "Шкаф" }!
        let socket = items.first { $0.name == "Розетка" }!
        let a = Distances.between(socket, table).map(\.value)
        XCTAssertEqual(a, ["15 см", "20 см", "25 см"])   // стол: z до -1.3, верх 0.75
        // стол до x -0.6 и z -0.5, шкаф от x 0.2 и z 0.85
        let b = Distances.between(table, wardrobe).map(\.value)
        XCTAssertEqual(b, ["157 см", "0 см", "157 см"])
        XCTAssertEqual(Distances.between(table, table).map(\.value), ["0 см", "0 см", "0 см"])
    }

    func testProjection() {
        // камера в начале координат смотрит вдоль -Z
        let meta = FrameMeta(image: "1.jpg", depth: nil, w: 1920, h: 1440, fx: 1400, fy: 1400, cx: 960, cy: 720,
                             matrix: [[1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0], [0, 0, 0, 1]], time: 0, exposure: 0, depthW: nil, depthH: nil)
        let view = PhotoMatcher.View(meta)!
        let p = view.project(SIMD3(0.5, 0.25, -2))!
        XCTAssertEqual(p.u, 960 + 350, accuracy: 0.001)
        XCTAssertEqual(p.v, 720 - 175, accuracy: 0.001)
        XCTAssertEqual(p.depth, 2, accuracy: 0.001)
        XCTAssertNil(view.project(SIMD3(0, 0, 1)))
        func box(_ x: Double, _ z: Double) -> [SIMD3<Double>] {
            PhotoMatcher.corners(ItemBody(kind: "box", layer: "furniture", name: "", geometry: Geometry(position: [x, -0.25, z], size: [0.5, 0.5, 0.5], yaw: 0.4)))
        }
        let center = PhotoMatcher.match(box(0, -2), view)!, side = PhotoMatcher.match(box(0.9, -2), view)!
        XCTAssertGreaterThan(center.score, side.score)
        XCTAssertNil(PhotoMatcher.match(box(0, 2), view))
    }

    func testCoverage() {
        func pose(_ yaw: Float, _ pitch: Float = 0) -> simd_float4x4 {
            simd_float4x4(simd_quatf(angle: -yaw, axis: SIMD3(0, 1, 0)) * simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0)))
        }
        var c = Coverage()
        XCTAssertEqual(Coverage.angles(pose(.pi / 2)).yaw, .pi / 2, accuracy: 0.001)
        XCTAssertEqual(Coverage.angles(pose(0, 0.5)).pitch, 0.5, accuracy: 0.001)
        c.add(pose(0.1))
        c.add(pose(0.1 - 2 * .pi / 12))
        XCTAssertEqual(c.hint, "Медленно веди камеру влево")   // ближе всего неснятое слева
        for n in 0..<12 { c.add(pose((Float(n) + 0.5) / 12 * 2 * .pi)) }
        c.look(pose(0.5))
        XCTAssertEqual(c.hint, "Подними камеру к потолку")
        for n in 0..<4 { c.add(pose((Float(n) + 0.5) * .pi / 2, 0.5)) }
        c.look(pose(0.5))
        XCTAssertEqual(c.hint, "Опусти камеру к полу")
        for n in 0..<4 { c.add(pose((Float(n) + 0.5) * .pi / 2, -0.6)) }
        XCTAssertTrue(c.complete)
        XCTAssertEqual(c.progress, 1, accuracy: 0.001)
    }

    private func wall(_ x: Double, _ z: Double, _ length: Double, _ yaw: Double = 0, bottom: Double = 0, height: Double = 2.6) -> ItemBody {
        ItemBody(kind: "box", layer: "walls", name: "Стена", geometry: Geometry(position: [x, bottom, z], size: [length, height, 0.1], yaw: yaw))
    }

    private func point(_ x: Double, _ y: Double, _ z: Double) -> ItemBody {
        ItemBody(kind: "point", layer: "electric", name: "Розетка", geometry: Geometry(position: [x, y, z]))
    }

    private func table(_ i: Int, _ items: [ItemBody]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: Distances.about(i, items).map { ($0.name, $0.value) })
    }

    /// Толщина стены условная: до поверхности ровно метр, а не 95 см.
    func testWallIsFlat() {
        let a = wall(0, 0, 4), b = wall(0, 3, 4), p = point(0, 1, 1)
        XCTAssertEqual(Distances.gap(Distances.solid(p)!, Distances.solid(a)!), 1, accuracy: 1e-9)
        XCTAssertEqual(Distances.gap(Distances.solid(a)!, Distances.solid(b)!), 3, accuracy: 1e-9)
    }

    /// Узкая Г-образная комната: средняя точка контура не помогает понять, где внутри.
    private var corner: [ItemBody] {
        // контур (x, z): 0,0 → 5,0 → 5,1 → 1,1 → 1,5 → 0,5
        [wall(2.5, 0, 5), wall(5, 0.5, 1, .pi / 2), wall(3, 1, 4), wall(1, 3, 4, .pi / 2), wall(0.5, 5, 1), wall(0, 2.5, 5, .pi / 2)]
    }

    func testInnerSideInLShape() {
        let w = corner
        XCTAssertEqual(Distances.inner(w[0], w), 1)    // z = 0, комната в сторону +Z
        XCTAssertEqual(Distances.inner(w[2], w), -1)   // z = 1, комната в сторону -Z
        XCTAssertEqual(Distances.inner(w[3], w), -1)   // x = 1, комната в сторону -X
        XCTAssertEqual(Distances.inner(w[5], w), 1)
        XCTAssertNil(Distances.inner(w[0], Array(w.prefix(2))))
    }

    func testInsideRoom() {
        let w = corner
        XCTAssertTrue(Distances.inside(SIMD2(0.5, 4), w))
        XCTAssertTrue(Distances.inside(SIMD2(4, 0.5), w))
        XCTAssertFalse(Distances.inside(SIMD2(3, 3), w))   // внутри габаритов, но снаружи комнаты
        XCTAssertFalse(Distances.inside(SIMD2(-1, 1), w))
        XCTAssertFalse(Distances.inside(SIMD2(1, 1), Array(w.prefix(2))))
    }

    /// Предметы не выходят за размеры лидара: допускаем только ручки и кран.
    @MainActor
    func testFurnitureKeepsMeasuredSize() {
        for name in ["Стол", "Стул", "Диван", "Кровать", "Шкаф", "Холодильник", "Плита", "Стиральная машина", "Ванна",
                     "Раковина", "Унитаз", "Телевизор", "Лестница", "Предмет"] {
            for s in [(0.5, 0.9, 0.5), (2.0, 0.6, 0.9), (0.9, 2.1, 2.0), (0.05, 0.05, 0.05), (1.2, 0.45, 2.1)] {
                let node = Furniture(w: s.0, h: s.1, d: s.2, color: .gray).build(name)
                XCTAssertFalse(node.childNodes.isEmpty, name)
                let (a, b) = node.flattenedClone().boundingBox
                XCTAssertLessThanOrEqual(Double(b.x - a.x), s.0 + 0.09, "\(name) \(s)")
                XCTAssertLessThanOrEqual(Double(b.z - a.z), s.2 + 0.09, "\(name) \(s)")
                XCTAssertLessThanOrEqual(Double(b.y - a.y), s.1 + 0.16, "\(name) \(s)")
            }
        }
    }

    func testSocketOnInnerCorner() {
        // розетка на стене z = 1, x = 2. Смотрим на +Z: справа -X, значит правый угол в x = 1
        let items = corner + [point(2, 0.3, 0.97)]
        let r = table(6, items)
        XCTAssertEqual(r["До правого угла"], "100 см")
        XCTAssertEqual(r["До левого угла"], "300 см")
        let open = table(1, [wall(0, 0, 4), point(1, 0.3, 0.02)])
        XCTAssertEqual(open["До ближнего угла"], "100 см")
        XCTAssertNil(open["До левого угла"])
    }

    func testUnevenFloorAndCeiling() {
        let items = [wall(0, 0, 4), wall(0, 3, 4, 0, bottom: -0.4, height: 2.2), point(0, 0.5, 2.95)]
        let r = table(2, items)
        XCTAssertEqual(r["От пола у стены 2"], "90 см")
        XCTAssertNil(r["До потолка"])
        XCTAssertNil(r["От пола"])
    }

    func testDoorNearCorner() {
        // дверь в 3 см от угла касается двух стен, но стоит вдоль первой
        let door = ItemBody(kind: "box", layer: "openings", name: "Дверь",
                            geometry: Geometry(position: [-1.57, 0, 0], size: [0.8, 2, 0.12], yaw: 0))
        let items = [wall(-2, 1.5, 3, .pi / 2), wall(0, 0, 4), wall(2, 1.5, 3, .pi / 2), wall(0, 3, 4), door]
        let r = table(4, items)   // смотрим на -Z: справа +X
        XCTAssertEqual(r["До левого угла"], "3 см")
        XCTAssertEqual(r["До правого угла"], "317 см")
    }

    func testRayHitsBoxSurface() {
        func view(_ m: [[Double]]) -> PhotoMatcher.View {
            PhotoMatcher.View(FrameMeta(image: "1.jpg", depth: nil, w: 1920, h: 1440, fx: 1400, fy: 1400, cx: 960, cy: 720,
                                        matrix: m, time: 0, exposure: 0, depthW: nil, depthH: nil))!
        }
        let v = view([[1, 0, 0, 0], [0, 1, 0, 1], [0, 0, 1, 0], [0, 0, 0, 1]])   // высота метр, взгляд вдоль -Z
        let box = ItemBody(kind: "box", layer: "furniture", name: "", geometry: Geometry(position: [0, 0.5, -3], size: [1, 1, 0.6], yaw: 0))
        let hit = PhotoMatcher.ray(box, v, 960, 720)!
        XCTAssertEqual(hit.near, 2.7, accuracy: 1e-6)
        XCTAssertEqual(hit.far, 3.3, accuracy: 1e-6)
        XCTAssertNil(PhotoMatcher.ray(box, v, 1500, 720))
        let turned = ItemBody(kind: "box", layer: "furniture", name: "", geometry: Geometry(position: [0, 0.5, -3], size: [1, 1, 0.6], yaw: .pi / 2))
        XCTAssertEqual(PhotoMatcher.ray(turned, v, 960, 720)!.near, 2.5, accuracy: 1e-6)
        XCTAssertEqual(PhotoMatcher.ray(wall(0, -4, 5), v, 960, 720)!.near, 4, accuracy: 0.01)
        // камера смотрит вдоль +X
        let side = view([[0, 0, -1, 0], [0, 1, 0, 1], [1, 0, 0, 0], [0, 0, 0, 1]])
        XCTAssertEqual(PhotoMatcher.ray(wall(3, 0, 5, .pi / 2), side, 960, 720)!.near, 3, accuracy: 0.01)
    }

    func testColorIgnoresOutliers() {
        XCTAssertEqual(PhotoMatcher.median([[200, 180, 20], [202, 181, 22], [0, 0, 0], [201, 179, 21], [255, 255, 255]]), "#c9b415")
        XCTAssertNil(PhotoMatcher.median([]))
    }

    /// Части архива вместе содержат все файлы, исходники остаются на месте.
    func testArchiveParts() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(newID()), dir = root.appendingPathComponent("photos")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for n in 1...5 { try Data((0..<40_000).map { _ in UInt8.random(in: 0...255) }).write(to: dir.appendingPathComponent("000\(n).jpg")) }
        try Data("{}\n".utf8).write(to: dir.appendingPathComponent(PhotoPack.list))
        try Data("x".utf8).write(to: dir.appendingPathComponent("mesh.ply.part"))
        XCTAssertEqual(PhotoPack.files(dir).count, 6)
        let packs = try PhotoPack.split(dir, to: root.appendingPathComponent("packs"), limit: 90_000)
        XCTAssertEqual(packs.count, 3)
        for pack in packs {
            let data = try Data(contentsOf: pack)
            XCTAssertEqual(Array(data.prefix(2)), [0x50, 0x4B])
            XCTAssertEqual(try Checksum.sha256(pack).count, 64)
        }
        XCTAssertEqual(PhotoPack.files(dir).count, 6)
        let sample = root.appendingPathComponent("abc.txt")
        try Data("abc".utf8).write(to: sample)
        XCTAssertEqual(try Checksum.sha256(sample), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testPhotoLimitWarnsEarly() {
        XCTAssertEqual(PhotoLimit(count: 799, limit: 1000).level, .fine)
        XCTAssertEqual(PhotoLimit(count: 800, limit: 1000).level, .soon)
        XCTAssertEqual(PhotoLimit(count: 999, limit: 1000).left, 1)
        XCTAssertEqual(PhotoLimit(count: 850, limit: 1000).text, "850 из 1000")
        XCTAssertEqual(PhotoLimit(count: 1000, limit: 1000).level, .full)
        XCTAssertEqual(PhotoLimit(count: 280, limit: 350).level, .soon)
        XCTAssertEqual(PhotoLimit(count: 10, limit: 350).warning, "")
    }

    func testSpeedHintIsRare() {
        var h = SpeedHint()
        XCTAssertEqual(h.bad("Медленнее", at: 0), "")
        XCTAssertEqual(h.bad("Медленнее", at: 1), "")
        h.good(at: 1.1)   // короткий рывок прошёл, молчим
        XCTAssertEqual(h.bad("Медленнее", at: 1.2), "")
        XCTAssertEqual(h.bad("Медленнее", at: 2.5), "")
        XCTAssertEqual(h.bad("Медленнее", at: 2.8), "Медленнее")
        XCTAssertEqual(h.bad("Медленнее", at: 4.5), "Медленнее")
        XCTAssertEqual(h.bad("Медленнее", at: 5), "", "показали две секунды и хватит")
        XCTAssertEqual(h.bad("Медленнее", at: 14), "")
        XCTAssertEqual(h.bad("Медленнее", at: 15), "Медленнее")
    }

    /// После паузы звук лежит отдельными файлами, запись экрана рядом: отправляется всё.
    func testVideoPackTakesAllParts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID()), dir = root.appendingPathComponent("video")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let names = ["info.json", "poses.jsonl", "audio.caf", "audio-1.caf", "screen-0.mp4", "video.mov"]
        for name in names + ["лишнее.txt"] { try Data(name.utf8).write(to: dir.appendingPathComponent(name)) }
        XCTAssertEqual(Set(VideoPack.names(dir)), Set(names))
        XCTAssertEqual(try VideoPack.split(dir, to: root.appendingPathComponent("film")).count, names.count)
    }

    func testStallCountsOnlyNewProgress() {
        let s = Stall(size: 26_000_000)
        s.moved(0.3)
        XCTAssertFalse(s.waited(3, limit: 5))
        XCTAssertFalse(s.waited(3, limit: 5), "за первые секунды передано много")
        s.moved(0.1)   // система начала файл сначала, это не движение
        XCTAssertFalse(s.waited(3, limit: 5))
        XCTAssertTrue(s.waited(3, limit: 5))
        XCTAssertTrue(s.stuck)
        // так было на телефоне: 16 КБ за 25 секунд, прогресс есть, но файл не дойдёт никогда
        let slow = Stall(size: 26_000_000)
        var caught = false
        for n in 1...25 {
            slow.moved(Double(n) * 650 / 26_000_000)
            caught = slow.waited(1, limit: 25)
        }
        XCTAssertTrue(caught)
        let moving = Stall(size: 26_000_000)
        for n in 1...60 {
            moving.moved(Double(n) * 60_000 / 26_000_000)
            XCTAssertFalse(moving.waited(1, limit: 25))
        }
    }

    /// Кадры как с камеры: 4 секунды по 30 кадров.
    private func film(_ dir: URL, _ name: String = "") throws -> VideoFile {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = try VideoFile(dir: dir, width: 1920, height: 1440)
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1920, 1440, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        let image = try XCTUnwrap(made)
        for n in 0..<120 {
            usleep(20_000)
            XCTAssertTrue(file.queue.sync { file.append(image, time: 1000 + Double(n) / 30, pose: Data("{}\n".utf8)) })
        }
        XCTAssertTrue(file.queue.sync { file.append(image, time: 900, pose: nil) }, "кадр из прошлого пропускаем, запись идёт")
        return file
    }

    func testVideoIsWrittenAndSplit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID()), dir = root.appendingPathComponent("video")
        let file = try film(dir)
        await file.finish()
        let asset = AVURLAsset(url: dir.appendingPathComponent(VideoPack.video))
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, 4, accuracy: 0.5)
        let loaded = try await asset.loadTracks(withMediaType: .video)
        let turn = try await XCTUnwrap(loaded.first).load(.preferredTransform)
        XCTAssertEqual(turn.b, 1, accuracy: 0.001)   // вертикальное
        XCTAssertTrue(VideoPack.exists(dir))

        let size = try Data(contentsOf: dir.appendingPathComponent(VideoPack.video)).count
        let limit = size / 3 + 1
        let packs = try VideoPack.split(dir, to: root.appendingPathComponent("film"), limit: limit)
        let poses = try Data(contentsOf: dir.appendingPathComponent(VideoPack.poses)).count
        XCTAssertEqual(packs.count, 3 + (poses + limit - 1) / limit)
        for pack in packs { XCTAssertEqual(Array(try Data(contentsOf: pack).prefix(2)), [0x50, 0x4B]) }
    }

    /// Приложение закрылось посреди съёмки: уже записанное должно открываться.
    func testUnfinishedVideoOpens() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        let file = try film(root)
        try await Task.sleep(for: .seconds(2))
        let copy = root.appendingPathComponent("copy.mov")
        try FileManager.default.copyItem(at: root.appendingPathComponent(VideoPack.video), to: copy)
        let seconds = try await AVURLAsset(url: copy).load(.duration).seconds
        XCTAssertGreaterThan(seconds, 1.5)
        await file.finish()
    }

    func testBrokenExtraDoesNotHideOthers() throws {
        let json = #"[{"kind":"point"},{"kind":"point","layer":"electric","name":"Розетка","status":"built","note":"","geometry":{"position":[1,0.3,2]},"id":"x","rev":7,"parent":"y","photos":["p1"]}]"#
        let list = try JSONDecoder().decode([Soft<Extra>].self, from: Data(json.utf8)).compactMap(\.value)
        XCTAssertEqual(list.map(\.body.name), ["Розетка"])
        XCTAssertEqual(list.first?.rev, 7)
        XCTAssertEqual(list.first?.unsure, false)
        XCTAssertEqual(list.first?.body.photos, ["p1"])
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(list[0].body)) as? [String: Any]
        XCTAssertEqual(sent?["parent"] as? String, "y")   // при подтверждении привязка и фото не теряются
        XCTAssertEqual(sent?["photos"] as? [String], ["p1"])
    }

    /// Черновики 0.4.0 должны читаться новой версией.
    func testOldDraftStillOpens() throws {
        let old = #"{"id":"a","title":"Кухня","layer":"scan","created":0,"marks":[],"lines":[],"queued":true}"#
        let draft = try JSONDecoder().decode(ScanDraft.self, from: Data(old.utf8))
        XCTAssertNil(draft.warning)
        let note = #"{"id":"a-photos","title":"Кухня","text":"","pack":true,"fileID":"a-photos-pack"}"#
        XCTAssertNil(try JSONDecoder().decode(NoteJob.self, from: Data(note.utf8)).parts)
    }
}
