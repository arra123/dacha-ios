import ARKit
import CoreImage
import ImageIO
import SwiftUI

/// Кадр для реалистичной модели. matrix: камера → мир по строкам, оси камеры как в OpenGL (x вправо, y вверх, z назад).
/// Снимок не поворачиваем: так он совпадает с матрицей и параметрами камеры ARKit.
struct FrameMeta: Codable {
    var image: String
    var depth: String?
    var w: Int
    var h: Int
    var fx: Double
    var fy: Double
    var cx: Double
    var cy: Double
    var matrix: [[Double]]
    var time: Double
    var exposure: Double
    var depthW: Int?
    var depthH: Int?
}

/// Сколько фото снято и сколько ещё влезет в одну съёмку.
struct PhotoLimit: Equatable {
    enum Level { case fine, soon, full }
    let count: Int, limit: Int

    var left: Int { max(0, limit - count) }
    /// Обычная строка: иначе система пишет «1 000» с пробелом.
    var text: String { "\(count) из \(limit)" }
    /// Предупреждаем за пятую часть до конца: на участке это 200 фото, хватит спокойно закончить.
    var level: Level { left == 0 ? .full : left * 5 <= limit ? .soon : .fine }
    var warning: String {
        switch level {
        case .fine: ""
        case .soon: "Осталось \(left) фото. Скоро заканчивай эту часть"
        case .full: "Фото закончились. Нажми «Готово» и сними остальное новой съёмкой"
        }
    }
}

/// Предупреждение о скорости: только если плохо дольше полутора секунд, на две секунды и не чаще раза в 12 секунд.
struct SpeedHint {
    private var since: TimeInterval?
    private var shown: TimeInterval?
    private var lastGood: TimeInterval = 0

    mutating func good(at time: TimeInterval) {
        lastGood = time
        since = nil
    }

    mutating func bad(_ text: String, at time: TimeInterval) -> String {
        if let shown, time - shown < 2 { return text }
        if since == nil { since = time }
        guard let since, time - since >= 1.5, shown.map({ time - $0 >= 12 }) ?? true else { return "" }
        shown = time
        return text
    }
}

/// Сам выбирает резкие кадры с новых ракурсов и сразу пишет их на диск.
@MainActor
final class FrameRecorder: ObservableObject {
    /// Комнату снимаем часто, участок большой: кадры реже, но их больше.
    let limit: Int
    private let outside: Bool

    @Published private(set) var count = 0
    @Published private(set) var hint = ""
    @Published private(set) var coverage = Coverage()
    private let dir: URL
    private weak var session: ARSession?
    private var timer: Timer?
    private var busy = false
    private var number = 0
    private var previous: (pose: simd_float4x4, time: TimeInterval)?
    private var saved: simd_float4x4?

    private lazy var screens = InterfaceShots(dir: dir)

    /// Сколько метров прошёл человек.
    @Published private(set) var walked = 0.0

    init(dir: URL, outside: Bool = false) {
        self.dir = dir
        self.outside = outside
        limit = outside ? 1000 : 600   // комнату и окна строим по фото: снимаем чаще и с запасом
    }

    func start(_ session: ARSession) {
        guard timer == nil else { return }
        self.session = session
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            hint = "Фото не записываются: \(error.localizedDescription)"
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        screens.start()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        screens.stop()
        session = nil
    }

    /// Останавливает съёмку и ждёт, пока допишется последний кадр.
    func finish() async {
        stop()
        while busy || screens.writing { try? await Task.sleep(for: .milliseconds(40)) }
    }

    private static func turn(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let q = simd_quatf(a).inverse * simd_quatf(b)
        return 2 * acos(min(1, abs(q.real))) * 180 / .pi
    }

    private static func shift(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let d = a.columns.3 - b.columns.3
        return simd_length(SIMD3(d.x, d.y, d.z))
    }

    private func say(_ text: String) {
        guard hint != text else { return }
        hint = text
        screens.soon()
    }

    private var calm = SpeedHint()

    /// Короткие рывки не повод дёргать человека: предупреждаем, только если так долго и кадры правда пропадают.
    private func slow(_ text: String, _ time: TimeInterval) { say(calm.bad(text, at: time)) }

    /// На паузе фото не снимаются и путь не считается, но положение в пространстве телефон помнит.
    var paused = false {
        didSet {
            previous = nil
            screens.paused = paused
            if paused { say("") }
        }
    }

    private func cover(_ pose: simd_float4x4) {
        var now = coverage
        now.add(pose)
        if now != coverage { coverage = now }
    }

    private func tick() {
        guard !paused, !busy, let frame = session?.currentFrame else { return }
        let pose = frame.camera.transform, time = frame.timestamp
        guard let before = previous, time > before.time else {
            if previous == nil { previous = (pose, time) }
            return
        }
        let step = Double(Self.shift(before.pose, pose))
        if step > 0.03, step < 1 { walked += step }   // прыжок больше метра это сбой положения, а не шаг
        previous = (pose, time)
        var now = coverage
        now.look(pose)
        if abs(now.yaw - coverage.yaw) > 0.05 { coverage = now }
        switch frame.camera.trackingState {
        case .normal: break
        case .limited(.excessiveMotion): return slow("Медленнее", time)
        case .limited(.insufficientFeatures): return slow("Здесь темно или пусто: наведи на предмет или включи фонарик", time)
        case .limited(.relocalizing): return slow("Вернись туда, где только что снимал", time)
        default: return   // камера только запускается
        }
        guard count < limit else {
            cover(pose)
            return say("")   // о лимите говорит отдельная плашка, видео и лидар пишутся дальше
        }
        // при быстром движении кадр смазан
        let dt = Float(time - before.time)
        guard Self.shift(before.pose, pose) / dt < (outside ? 1.1 : 0.5), Self.turn(before.pose, pose) / dt < 40 else {
            return slow("Медленнее", time)
        }
        calm.good(at: time)
        // чем больше снято, тем реже кадры: на долгий обход тоже должно хватить
        let k: Float = outside ? (count < 500 ? 2.5 : 4) : count < 300 ? 1 : count < 450 ? 1.6 : 2.5
        if let saved, Self.shift(saved, pose) < 0.1 * k, Self.turn(saved, pose) < 8 * k { return say("") }
        if number % 20 == 0, let free = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < 1_500_000_000 {
            cover(pose)
            return say("Мало места, новые фото не сохраняются")
        }
        say("")
        busy = true
        number += 1
        let shot = Shot(frame, number: number)
        let dir = dir
        Task {
            let error = await Task.detached(priority: .utility) { () -> String? in
                do {
                    try shot.write(to: dir)
                    return nil
                } catch { return error.localizedDescription }
            }.value
            if let error { say("Фото не записалось: \(error)") } else {
                saved = pose
                count += 1
                coverage.add(pose)
            }
            busy = false
        }
    }
}

/// Одновременно пишется один кадр, чтобы не держать много буферов ARKit.
private struct Shot: @unchecked Sendable {
    private static let context = CIContext()
    private let image: CVPixelBuffer
    private let depth: Data?
    private var meta: FrameMeta

    init(_ frame: ARFrame, number: Int) {
        image = frame.capturedImage
        let name = String(format: "%04d", number)
        let k = frame.camera.intrinsics, t = frame.camera.transform, size = frame.camera.imageResolution
        let depthMap = frame.sceneDepth.flatMap { Self.millimeters($0) }
        depth = depthMap?.data
        meta = FrameMeta(
            image: "\(name).jpg", depth: depthMap == nil ? nil : "\(name).depth",
            w: Int(size.width), h: Int(size.height),
            fx: Double(k[0][0]), fy: Double(k[1][1]), cx: Double(k[2][0]), cy: Double(k[2][1]),
            matrix: (0..<4).map { row in (0..<4).map { Double(t[$0][row]) } },
            time: frame.timestamp, exposure: frame.camera.exposureDuration,
            depthW: depthMap?.width, depthH: depthMap?.height)
    }

    /// Глубина в миллиметрах, UInt16 little-endian. Ноль: данных нет или им нельзя доверять.
    private static func millimeters(_ scene: ARDepthData) -> (data: Data, width: Int, height: Int)? {
        let map = scene.depthMap
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), row = CVPixelBufferGetBytesPerRow(map)

        var sure: CVPixelBuffer?
        if let c = scene.confidenceMap, CVPixelBufferGetWidth(c) == w, CVPixelBufferGetHeight(c) == h { sure = c }
        if let sure { CVPixelBufferLockBaseAddress(sure, .readOnly) }
        defer { if let sure { CVPixelBufferUnlockBaseAddress(sure, .readOnly) } }
        let sureBase = sure.flatMap { CVPixelBufferGetBaseAddress($0) }
        let sureRow = sure.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        var out = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            let line = base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)
            let trust = sureBase?.advanced(by: y * sureRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                let v = line[x]
                if let trust, Int(trust[x]) == ARConfidenceLevel.low.rawValue { continue }
                if v.isFinite, v > 0, v < 65 { out[y * w + x] = UInt16(v * 1000).littleEndian }
            }
        }
        return (out.withUnsafeBufferPointer { Data(buffer: $0) }, w, h)
    }

    func write(to dir: URL) throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = Self.context.jpegRepresentation(
                of: CIImage(cvPixelBuffer: image), colorSpace: space,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.85])
        else { throw AppError("снимок не сжался") }
        try jpeg.write(to: dir.appendingPathComponent(meta.image), options: .atomic)
        if let depth, let name = meta.depth { try depth.write(to: dir.appendingPathComponent(name), options: .atomic) }
        // строку добавляем последней: в списке бывают только полностью записанные кадры
        var line = try JSONEncoder().encode(meta)
        line.append(0x0A)
        let list = dir.appendingPathComponent(PhotoPack.list)
        if !FileManager.default.fileExists(atPath: list.path) {
            try line.write(to: list, options: .atomic)
        } else {
            let file = try FileHandle(forWritingTo: list)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: line)
        }
    }
}

/// Снимки самого приложения во время съёмки: по ним потом видно, какие подсказки и ошибки были на экране.
/// Имя это время по тем же часам, что у кадров видео: ui-<миллисекунды>.jpg.
@MainActor
final class InterfaceShots {
    private let dir: URL
    private var timer: Timer?
    private var count = 0
    private var last = 0.0
    private(set) var writing = false
    var paused = false

    init(dir: URL) { self.dir = dir }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.take() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Подсказка сменилась: ждём, пока она появится на экране, и снимаем, но не чаще раза в секунду.
    func soon() {
        guard timer != nil else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            if CACurrentMediaTime() - last > 1 { take() }
        }
    }

    private func take() {
        // съёмка важнее: горячий телефон не нагружаем, больше 700 снимков не делаем
        let heat = ProcessInfo.processInfo.thermalState
        guard timer != nil, !paused, !writing, count < 700, heat != .serious, heat != .critical,
              UIApplication.shared.applicationState == .active,
              let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
        let now = CACurrentMediaTime()
        last = now
        count += 1
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.5
        format.opaque = true
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        let url = dir.appendingPathComponent("ui-\(Int(now * 1000)).jpg")
        writing = true
        Task.detached(priority: .utility) { [weak self] in
            try? image.jpegData(compressionQuality: 0.5)?.write(to: url, options: .atomic)
            await self?.wrote()
        }
    }

    private func wrote() { writing = false }
}

enum PhotoPack {
    static let list = "frames.jsonl"

    static func count(_ dir: URL) -> Int {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(list)) else { return 0 }
        return data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
    }

    /// Всё, что нужно отправить: кадры, глубина, список кадров, сетка, исходные данные RoomPlan.
    static func files(_ dir: URL) -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        return all.filter { ["jpg", "depth", "jsonl", "json", "ply"].contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Несколько архивов примерно по 10 МБ: после обрыва повторяется только одна часть, а не вся съёмка.
    static func split(_ dir: URL, to out: URL, limit: Int = 10_000_000) throws -> [URL] {
        let fm = FileManager.default
        try? fm.removeItem(at: out)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        var groups: [[URL]] = [[]]
        var size = 0
        for url in files(dir) {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size + bytes > limit, !groups[groups.count - 1].isEmpty {
                groups.append([])
                size = 0
            }
            groups[groups.count - 1].append(url)
            size += bytes
        }
        return try groups.filter { !$0.isEmpty }.enumerated().map { n, group in
            let folder = out.appendingPathComponent("part-\(n)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for url in group {
                let target = folder.appendingPathComponent(url.lastPathComponent)
                // ссылка вместо копии: второй раз место не занимаем
                do { try fm.linkItem(at: url, to: target) } catch { try fm.copyItem(at: url, to: target) }
            }
            let pack = out.appendingPathComponent("\(n).zip")
            try zip(folder, to: pack)
            try? fm.removeItem(at: folder)
            return pack
        }
    }

    /// Системный способ собрать папку в zip. Временный архив живёт только внутри блока, поэтому сразу копируем его.
    static func zip(_ dir: URL, to target: URL) throws {
        let part = target.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)
        var outer: NSError?
        var inner: (any Error)?
        NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &outer) { url in
            do { try FileManager.default.copyItem(at: url, to: part) } catch { inner = error }
        }
        if let error = outer ?? inner {
            try? FileManager.default.removeItem(at: part)
            throw error
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: part, to: target)
    }
}
