#if !targetEnvironment(simulator)
import ARKit
import AVFoundation
import Combine
import RealityKit
import RoomPlan
import SwiftUI

@MainActor
enum Device {
    static var canScan: Bool {
        let mesh = MeshModel.supported
        return RoomCaptureSession.isSupported && mesh
    }
}

/// В данных RoomPlan могут быть бесконечность и «не число», обычный JSON такое не записывает.
enum RoomFile {
    static func encode(_ room: CapturedRoomData) throws -> Data {
        let e = JSONEncoder()
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        let data = try e.encode(room)
        _ = try decode(data)   // записанное должно читаться обратно
        return data
    }

    static func decode(_ data: Data) throws -> CapturedRoomData {
        let d = JSONDecoder()
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return try d.decode(CapturedRoomData.self, from: data)
    }
}

enum RoomBuild {
    static func run(raw: URL, usdz: URL) async throws -> [ItemBody] {
        let data = try RoomFile.decode(Data(contentsOf: raw))
        let room = try await RoomBuilder(options: [.beautifyObjects]).capturedRoom(from: data)
        try? FileManager.default.removeItem(at: usdz)
        try room.export(to: usdz)
        return RoomItems.items(room)
    }
}

/// Данные RoomPlan только читаем, поэтому их можно кодировать в фоне.
private struct Boxed: @unchecked Sendable { let value: CapturedRoomData }

/// Без доступа к камере показываем понятный экран, а не пустую съёмку.
struct CameraBlocked: View {
    var what = "камере"
    var name = "Камера"
    let close: () -> Void

    var body: some View {
        CaptureStatus(title: "Нет доступа к \(what)", detail: "Открой настройки и включи «\(name)»", leave: close)
            .overlay(alignment: .bottom) {
                Button("Открыть настройки") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .buttonStyle(BigButton()).padding(24)
            }
    }
}

// MARK: - Сетка лидара

@MainActor
final class MeshModel: NSObject, ObservableObject {
    enum Phase { case scanning, stopped, writing, saved }

    @Published private(set) var phase: Phase = .scanning
    @Published private(set) var notice = ""
    @Published private(set) var draft: ScanDraft?
    let pins = Pins()
    let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
    private var shown: [UUID: AnchorEntity] = [:]
    private var captured: [ARMeshAnchor] = []
    private var started = false
    private let id = newID()
    private let created = Date()
    @Published private(set) var recorder: FrameRecorder?
    private(set) var video: VideoRecorder?
    @Published private(set) var blocked = false
    @Published private(set) var noVoice = false
    private var saver: Timer?
    private var saving = false
    private var lowMemory: (any NSObjectProtocol)?
    /// Сетку большого участка пишем кусками: готовый кусок на диск, память освобождаем.
    private var part = 0
    private var rolledAt = Date.distantPast
    private var config = ARWorldTrackingConfiguration()
    private var drafts: Drafts?
    private var time: BackgroundTime?
    private var reason: String?
    /// Человек сам выбрал «Удалить съёмку». Во всех других случаях снятое остаётся.
    var discard = false

    static var supported: Bool { ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) }

    func start(_ drafts: Drafts) {
        guard !started else { return }
        started = true
        self.drafts = drafts
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else { return blocked = true }
            // на участке голос обязателен: по нему потом строим план
            guard await VideoRecorder.askMicrophone() else { return noVoice = true }
            if started, phase == .scanning { run(drafts) }
        }
    }

    private func draftNow() -> ScanDraft {
        ScanDraft(id: id, title: scanTitle("Участок"), layer: "terrain", created: created,
                  marks: pins.savedMarks, lines: pins.savedLines, warning: reason)
    }

    private func run(_ drafts: Drafts) {
        drafts.hold(id)
        drafts.checkpoint(draftNow())
        pins.onChange = { [weak self] in
            guard let self else { return }
            self.drafts?.checkpoint(self.draftNow())
        }
        pins.session = view.session
        view.session.delegate = self
        pins.onAdd = { [weak self] anchor, isMark in
            guard let self else { return }
            let entity = AnchorEntity(anchor: anchor)
            entity.addChild(ModelEntity(mesh: .generateSphere(radius: isMark ? 0.03 : 0.015),
                                        materials: [UnlitMaterial(color: isMark ? .systemPink : .systemBlue)]))
            self.view.scene.addAnchor(entity)
            self.shown[anchor.identifier] = entity
        }
        pins.onRemove = { [weak self] id in
            if let entity = self?.shown.removeValue(forKey: id) { self?.view.scene.removeAnchor(entity) }
        }
        config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        config.sceneReconstruction = .mesh
        config.planeDetection = [.horizontal, .vertical]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { config.frameSemantics.insert(.sceneDepth) }
        view.debugOptions.insert(.showSceneUnderstanding)
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors, .resetSceneReconstruction])
        let recorder = FrameRecorder(dir: drafts.photos(id), outside: true)
        recorder.start(view.session)
        let video = VideoRecorder(dir: drafts.video(id))
        video.start(view.session)
        self.video = video
        self.recorder = recorder
        Awake.on()
        // сетку пишем на диск по ходу съёмки: после вылета останется почти всё
        saver = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchMemory() }
        }
        lowMemory = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rollMesh(urgent: true) }
        }
    }

    private var ticks = 0

    private func watchMemory() {
        ticks += 1
        // место под сетку берём заранее, не дожидаясь предупреждения системы
        let free = os_proc_available_memory()
        if free > 0, free < 900_000_000 { rollMesh(urgent: false) } else if ticks % 6 == 0 { saveMesh() }
    }

    private func meshTarget() -> URL? {
        guard let drafts else { return nil }
        return part == 0 ? try? drafts.meshFile(draftNow()) : drafts.photos(id).appendingPathComponent("mesh-\(part).ply")
    }

    private func meshes() -> [ARMeshAnchor] {
        view.session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
    }

    private func saveMesh() {
        let anchors = meshes()
        guard phase == .scanning, !saving, !anchors.isEmpty, let target = meshTarget() else { return }
        saving = true
        let box = Meshes(list: anchors)
        Task {
            await Task.detached(priority: .utility) { try? PLY.write(box.list, to: target) }.value
            saving = false
        }
    }

    /// Готовый кусок сетки пишем на диск и начинаем следующий. Система координат прежняя, съёмка не прерывается.
    private func rollMesh(urgent: Bool) {
        guard phase == .scanning, !saving else { return }
        let gap = Date().timeIntervalSince(rolledAt)
        if gap < 20 {
            // кусок только что записали, а памяти всё равно нет: дальше снимать опасно
            if urgent, os_proc_available_memory() < 250_000_000 {
                capture("Не хватает оперативной памяти (место на iPhone тут ни при чём). Всё снятое сохранено, остальное сними новой частью.")
            }
            return
        }
        let anchors = meshes()
        guard !anchors.isEmpty, let target = meshTarget() else { return }
        rolledAt = Date()
        saving = true
        let box = Meshes(list: anchors)
        Task {
            let saved = await Task.detached(priority: .userInitiated) { () -> Bool in
                do {
                    try PLY.write(box.list, to: target)
                    return true
                } catch { return false }
            }.value
            saving = false
            // не записалось: ничего не сбрасываем, попробуем ещё раз
            guard saved, phase == .scanning else { return }
            part += 1
            view.session.run(config, options: [.resetSceneReconstruction])
        }
    }

    /// Готовые куски сетки только читаем.
    private struct Meshes: @unchecked Sendable { let list: [ARMeshAnchor] }

    private func calm() {
        saver?.invalidate()
        saver = nil
        if let lowMemory { NotificationCenter.default.removeObserver(lowMemory) }
        lowMemory = nil
    }

    func close() {
        calm()
        let running = recorder != nil
        recorder?.stop()
        video?.stop()
        if running { Awake.off() }
        started = false
        guard running, let drafts else { return view.session.pause() }
        if discard {
            view.session.pause()
            let recorder = recorder, video = video, id = id
            Task {
                await recorder?.finish()
                await video?.finish()
                drafts.release(id)
                drafts.remove(id)
            }
        } else if phase == .scanning {
            capture("Съёмка закрылась раньше времени")   // сохранит сама
        } else if phase == .stopped {
            drafts.release(id)   // фото и отметки уже на диске
        }
    }

    /// Запоминаем сетку и метки до паузы. Продолжать после этого нельзя: координаты могут сместиться.
    private func capture(_ reason: String) {
        guard phase == .scanning else { return }
        calm()
        recorder?.stop()
        video?.stop()
        pins.freeze()
        captured = meshes()
        view.session.pause()
        notice = reason
        if !reason.isEmpty { self.reason = reason }
        phase = .stopped
        drafts?.checkpoint(draftNow())
        // прервалось не по кнопке: сохраняем сразу, человек может и не вернуться
        guard !reason.isEmpty, let drafts else { return }
        time = BackgroundTime("save-mesh")
        Task {
            await save(drafts: drafts)
            time?.end()
        }
    }

    fileprivate func interrupted() { capture("Съёмка прервалась. Сохрани то, что снято до перерыва.") }

    fileprivate func failed(_ text: String) { capture(text) }

    func save(drafts: Drafts) async {
        if phase == .scanning {
            let ready = part > 0 || !meshes().isEmpty
            // без сетки сохраняем то, что есть: видео и голос тоже ценные
            guard ready || (video?.seconds ?? 0) > 5 else {
                notice = "Сетки пока нет: обведи телефоном поверхность"
                return
            }
            capture("")
        }
        guard phase == .stopped else { return }
        phase = .writing
        do {
            await recorder?.finish()
            await video?.finish()
            while saving { try? await Task.sleep(for: .milliseconds(100)) }   // два файла сетки одновременно не пишем
            let new = draftNow(), anchors = captured
            if !anchors.isEmpty {
                try drafts.folder(id)
                guard let target = meshTarget() else { throw AppError("Не получилось создать файл сетки") }
                try await Task.detached(priority: .userInitiated) { try PLY.write(anchors, to: target) }.value
            } else if part == 0, (recorder?.count ?? 0) == 0, !VideoPack.exists(drafts.video(id)) { throw AppError("Сохранять нечего: ничего не снято") }
            try drafts.save(new)
            captured = []
            drafts.release(id)
            draft = new
            phase = .saved
        } catch {
            notice = error.localizedDescription
            phase = .stopped
        }
    }
}

extension MeshModel: ARSessionDelegate {
    // delegateQueue не задан, поэтому ARKit вызывает эти методы на главном потоке
    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        MainActor.assumeIsolated { interrupted() }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: any Error) {
        let denied = (error as? ARError)?.code == .cameraUnauthorized
        let text = denied ? "Нет доступа к камере. Включи его: Настройки → Дача → Камера." : error.localizedDescription
        MainActor.assumeIsolated { failed(text) }
    }
}

enum PLY {
    /// Двоичный PLY в метрах, координаты мира ARKit. Пишем кусками, чтобы не держать весь скан в памяти.
    static func write(_ anchors: [ARMeshAnchor], to target: URL) throws {
        let vertices = anchors.reduce(0) { $0 + $1.geometry.vertices.count }
        let faces = anchors.reduce(0) { $0 + $1.geometry.faces.count }
        guard vertices > 0, faces > 0 else { throw AppError("Сетка пустая") }
        let need = Int64(vertices) * 12 + Int64(faces) * 13 + 50_000_000
        let folder = target.deletingLastPathComponent()
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < need {
            throw AppError("Мало места: освободи \((need - free) / 1_000_000 + 1) МБ и нажми «Повторить»")
        }
        let url = target.appendingPathExtension("part")
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: url) } }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw AppError("Нет места для скана") }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let header = "ply\nformat binary_little_endian 1.0\nelement vertex \(vertices)\n"
            + "property float x\nproperty float y\nproperty float z\n"
            + "element face \(faces)\nproperty list uchar uint vertex_indices\nend_header\n"
        try file.write(contentsOf: Data(header.utf8))

        for anchor in anchors {
            let source = anchor.geometry.vertices
            let base = source.buffer.contents().advanced(by: source.offset)
            var out = [Float]()
            out.reserveCapacity(source.count * 3)
            for i in 0..<source.count {
                let p = base.advanced(by: i * source.stride).assumingMemoryBound(to: Float.self)
                let w = anchor.transform * SIMD4<Float>(p[0], p[1], p[2], 1)
                out.append(w.x)
                out.append(w.y)
                out.append(w.z)
            }
            try file.write(contentsOf: out.withUnsafeBufferPointer { Data(buffer: $0) })
        }
        var shift: UInt32 = 0
        for anchor in anchors {
            let source = anchor.geometry.faces
            guard source.indexCountPerPrimitive == 3, source.bytesPerIndex == 4 else { throw AppError("Неизвестный вид сетки") }
            let index = source.buffer.contents().assumingMemoryBound(to: UInt32.self)
            var out = Data(capacity: source.count * 13)
            for f in 0..<source.count {
                out.append(3)
                var tri = (index[f * 3] + shift, index[f * 3 + 1] + shift, index[f * 3 + 2] + shift)
                withUnsafeBytes(of: &tri) { out.append(contentsOf: $0) }
            }
            try file.write(contentsOf: out)
            shift += UInt32(anchor.geometry.vertices.count)
        }
        try file.close()
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: url, to: target)
        complete = true
    }
}

struct MeshContainer: UIViewRepresentable {
    let model: MeshModel
    func makeUIView(context: Context) -> ARView { model.view }
    func updateUIView(_ view: ARView, context: Context) {}
}

struct MeshScanScreen: View {
    let saved: (String) -> Void
    @StateObject private var model = MeshModel()
    @EnvironmentObject private var drafts: Drafts
    @Environment(\.dismiss) private var dismiss
    @State private var leaving = false

    var body: some View {
        ZStack {
            MeshContainer(model: model).ignoresSafeArea()
            if model.phase == .scanning, let recorder = model.recorder {
                LiveChrome(recorder: recorder, video: model.video, pins: model.pins, items: [],
                           advice: model.notice, outside: true, close: { leaving = true }) { finish() }
            } else if model.blocked {
                CameraBlocked { dismiss() }
            } else if model.noVoice {
                CameraBlocked(what: "микрофону", name: "Микрофон") { dismiss() }
            } else if model.phase != .scanning {
                CaptureStatus(title: model.phase == .stopped ? "Съёмка остановлена" : "Сохраняю", detail: model.notice,
                              busy: model.phase != .stopped, retry: model.phase == .stopped ? { finish() } : nil,
                              leaveTitle: "Выйти, фото и отметки останутся", leave: model.phase == .stopped ? { dismiss() } : nil)
            }
        }
        .onAppear { model.start(drafts) }
        .onDisappear { model.close() }
        .onChange(of: model.phase) { _, phase in
            if phase == .saved, let draft = model.draft { saved(draft.id) }
        }
        .confirmLeave($leaving) {
            model.discard = true
            dismiss()
        }
    }

    private func finish() { Task { await model.save(drafts: drafts) } }
}

/// Отдельный экран, чтобы подсказки обновлялись и не перерисовывали камеру.
struct LiveChrome: View {
    @ObservedObject var recorder: FrameRecorder
    let video: VideoRecorder?
    @ObservedObject var pins: Pins
    let items: [ItemBody]
    let advice: String
    var outside = false
    let close: () -> Void
    let done: () -> Void
    private var paused: AnyPublisher<Bool, Never> { video?.$paused.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher() }

    var body: some View {
        // постоянных советов нет: что ещё не снято, видно по кругу. Пишем, только когда есть что сказать
        let ready = !outside && recorder.coverage.complete ? "Всё снято, можно нажать «Готово»" : ""
        let hint = [pins.message, advice, recorder.hint].first { !$0.isEmpty } ?? ready
        CaptureChrome(hint: hint, walked: outside ? recorder.walked : nil,
                      photos: PhotoLimit(count: recorder.count, limit: recorder.limit), coverage: recorder.coverage, video: video, items: items, points: pins.points.count + pins.marks.count,
                      close: close, mark: { pins.add($0) }, reference: { pins.addMark($0) },
                      undo: pins.canUndo ? { pins.undoLast() } : nil, done: done)
            .onReceive(paused) { if recorder.paused != $0 { recorder.paused = $0 } }   // издатель повторяет значение при каждом обновлении экрана
            .onChange(of: pins.message) { _, text in
                guard !text.isEmpty else { return }
                Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    if pins.message == text { pins.message = "" }
                }
            }
    }
}

// MARK: - Комнаты (RoomPlan)

/// Одна комната: один скан со своей системой координат и своими метками. Комнаты сводим только по меткам.
/// Общая ARSession и StructureBuilder могут сдвинуть начало координат, поэтому без проверки на iPhone их не используем.
@MainActor
final class RoomModel: NSObject, ObservableObject {
    enum Phase { case scanning, stopping, saved, failed, closed }

    @Published private(set) var phase: Phase = .scanning
    @Published private(set) var notice = ""
    @Published private(set) var draft: ScanDraft?
    let pins = Pins()
    let arSession = ARSession()
    private(set) lazy var view: RoomCaptureView = {
        let v = RoomCaptureView(frame: .zero, arSession: arSession)
        v.captureSession.delegate = self
        v.isModelEnabled = false   // вместо макета RoomPlan показываем план с сантиметрами
        return v
    }()
    private var started = false
    @Published private(set) var liveItems: [ItemBody] = []
    private var liveAt = Date.distantPast
    private var unsaved: CapturedRoomData?
    private var storing = false
    private var meshJob: Task<Void?, Never>?
    private let id = newID()
    private let created = Date()
    @Published private(set) var recorder: FrameRecorder?
    private(set) var video: VideoRecorder?
    private var drafts: Drafts?
    private var warning: String?
    private var time: BackgroundTime?
    private var awake = false
    /// Подсказка самого RoomPlan важнее нашей.
    @Published private(set) var coach = ""
    @Published private(set) var blocked = false
    /// Сохранение затянулось: показываем выход, запись при этом продолжается.
    @Published private(set) var slow = false
    /// Человек сам выбрал «Удалить съёмку». Во всех других случаях снятое остаётся.
    var discard = false
    /// Пока съёмка не записана, модель живёт и без своего экрана.
    private static var alive: [String: RoomModel] = [:]

    func start(_ drafts: Drafts) {
        guard !started else { return }
        started = true
        self.drafts = drafts
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else { return blocked = true }
            _ = await VideoRecorder.askMicrophone()   // без микрофона видео будет без звука
            if started, phase == .scanning { run(drafts) }
        }
    }

    private func draftNow() -> ScanDraft {
        ScanDraft(id: id, title: scanTitle("Комната"), layer: "scan", created: created,
                  marks: pins.savedMarks, lines: pins.savedLines, warning: warning)
    }

    private func run(_ drafts: Drafts) {
        drafts.hold(id)
        drafts.checkpoint(draftNow())
        pins.session = arSession
        pins.onChange = { [weak self] in
            guard let self else { return }
            self.drafts?.checkpoint(self.draftNow())
        }
        view.captureSession.run(configuration: RoomCaptureSession.Configuration())
        // кадры берём опросом: делегат ARSession нужен самому RoomPlan
        let recorder = FrameRecorder(dir: drafts.photos(id))
        recorder.start(arSession)
        let video = VideoRecorder(dir: drafts.video(id))
        video.start(arSession)
        self.video = video
        self.recorder = recorder
        awake = true
        Awake.on()
    }

    func finishRoom(_ reason: String = "") {
        guard phase == .scanning, recorder != nil else { return }
        if !reason.isEmpty { warning = reason }
        settle()
        view.captureSession.stop()
    }

    /// Всё, что нужно успеть до ответа RoomPlan: отметки на диск, сетка лидара, время в фоне.
    private func settle() {
        guard phase == .scanning else { return }
        phase = .stopping
        Self.alive[id] = self
        if time == nil { time = BackgroundTime("save-room") }
        recorder?.stop()
        video?.stop()
        pins.freeze()
        drafts?.checkpoint(draftNow())
        grabMesh()
        Task {
            try? await Task.sleep(for: .seconds(25))
            if phase == .stopping { slow = true }
            try? await Task.sleep(for: .seconds(95))
            if phase == .stopping, unsaved == nil { await giveUp() }
        }
    }

    /// RoomPlan так и не ответил: сохраняем фото, сетку и отметки.
    private func giveUp() async {
        await recorder?.finish()
        await video?.finish()
        _ = await meshJob?.value
        guard phase == .stopping, unsaved == nil else { return }
        warning = [warning, "Лидар не вернул готовую комнату, сохранены фото и отметки."].compactMap { $0 }.joined(separator: " ")
        keep(draftNow())
    }

    func away() {
        if phase == .scanning, recorder != nil, time == nil { time = BackgroundTime("save-room") }
    }

    func back() {
        guard phase == .scanning else { return }
        time?.end()
        time = nil
    }

    func close() {
        started = false
        guard let recorder, let drafts else { return arSession.pause() }
        if discard, phase != .saved {
            let running = phase == .scanning, id = id
            phase = .closed   // поздний ответ RoomPlan после удаления не обрабатываем
            recorder.stop()
            video?.stop()
            if running { view.captureSession.stop() }
            unsaved = nil
            release()
            let video = video
            Task {
                await recorder.finish()
                await video?.finish()
                drafts.remove(id)
            }
        } else if phase == .scanning {
            finishRoom("Съёмка закрылась раньше времени.")
        } else if phase == .failed {
            release()   // фото, отметки и то, что успело записаться, остаются на диске
        }
    }

    private func release() {
        arSession.pause()
        if awake { Awake.off() }
        awake = false
        drafts?.release(id)
        time?.end()
        time = nil
        Self.alive[id] = nil
    }

    private var pace = SpeedHint()
    private var nag: Task<Void, Never>?

    /// RoomPlan просит «медленнее» на каждое движение. Показываем, только если просит долго.
    fileprivate func advise(_ text: String) {
        nag?.cancel()
        guard text == "Медленнее" else {
            if text.isEmpty { pace.good(at: CACurrentMediaTime()) }
            if coach != text { coach = text }
            return
        }
        nag = Task { [weak self] in
            while !Task.isCancelled, let self {
                let now = pace.bad(text, at: CACurrentMediaTime())
                if coach != now { coach = now }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// Если RoomPlan строит и сетку лидара, сохраняем её вместе с фото: она передаёт настоящую форму.
    private func grabMesh() {
        guard let drafts, let anchors = arSession.currentFrame?.anchors.compactMap({ $0 as? ARMeshAnchor }), !anchors.isEmpty else { return }
        let target = drafts.photos(id).appendingPathComponent("mesh.ply")
        meshJob = Task.detached(priority: .userInitiated) { try? PLY.write(anchors, to: target) }
    }

    fileprivate func show(_ items: [ItemBody]) {
        guard phase == .scanning, Date().timeIntervalSince(liveAt) > 0.4 else { return }
        liveAt = Date()
        liveItems = items.filter { $0.kind == "box" }
    }

    fileprivate func received(_ data: CapturedRoomData, _ failure: String?) {
        guard phase == .scanning || phase == .stopping else { return }
        if let failure {
            warning = [warning, "Съёмка остановилась: \(failure)"].compactMap { $0 }.joined(separator: " ")
        }
        unsaved = data
        settle()   // если RoomPlan остановился сам
        Task { await store() }
    }

    /// Исходные данные и готовую комнату сохраняем независимо: одно выручает, если не вышло другое.
    func store() async {
        guard let drafts, !storing, phase == .stopping || phase == .failed else { return }
        guard let data = unsaved else {
            if phase == .failed { keep(draftNow()) }   // RoomPlan данных не дал, сохраняем остальное
            return
        }
        storing = true
        defer { storing = false }
        phase = .stopping
        notice = warning ?? ""
        await recorder?.finish()
        await video?.finish()
        _ = await meshJob?.value
        guard phase == .stopping else { return }

        var new = draftNow()
        var problems: [String] = []
        var rawSaved = false
        let raw = drafts.file(id, "room.json"), usdz = drafts.file(id, "scan.usdz"), box = Boxed(value: data)
        do {
            try drafts.folder(id)
            try await Task.detached(priority: .userInitiated) {
                try RoomFile.encode(box.value).write(to: raw, options: .atomic)
            }.value
            rawSaved = true
        } catch { problems.append("Исходные данные: \(explain(error))") }
        // если сборка уронит приложение, при следующем запуске это будет уже вторая попытка
        new.buildTries = 1
        drafts.checkpoint(new)
        do {
            let room = try await RoomBuilder(options: [.beautifyObjects]).capturedRoom(from: data)
            try? FileManager.default.removeItem(at: usdz)
            try room.export(to: usdz)
            new.lines = RoomItems.items(room) + new.lines
            new.processed = true
        } catch {
            try? FileManager.default.removeItem(at: usdz)
            // исходные данные на диске: сборку повторим позже, предупреждать рано
            if !rawSaved { problems.append("Сборка: \(explain(error))") }
        }
        guard phase == .stopping else { return }
        if new.processed != true, !problems.isEmpty {
            new.warning = ([new.warning].compactMap { $0 } + problems).joined(separator: ". ")
        }
        keep(new)
    }

    private func keep(_ new: ScanDraft) {
        guard let drafts else { return }
        do {
            try drafts.save(new)
            unsaved = nil
            draft = new
            release()
            phase = .saved
        } catch {
            notice = "Не записалось: \(explain(error)). Освободи место и нажми «Повторить»."
            phase = .failed
        }
    }
}

extension RoomModel: RoomCaptureSessionDelegate {
    nonisolated func captureSession(_ session: RoomCaptureSession, didProvide instruction: RoomCaptureSession.Instruction) {
        let text: String
        switch instruction {
        case .moveCloseToWall: text = "Подойди ближе к стене"
        case .moveAwayFromWall: text = "Отойди от стены"
        case .slowDown: text = "Медленнее"
        case .turnOnLight: text = "Включи свет"
        case .lowTexture: text = "Наведи камеру на угол или предмет"
        case .normal: text = ""
        @unknown default: text = ""
        }
        Task { @MainActor in self.advise(text) }
    }

    nonisolated func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
        let items = RoomItems.items(room)
        Task { @MainActor in self.show(items) }
    }

    nonisolated func captureSession(_ session: RoomCaptureSession, didEndWith data: CapturedRoomData, error: (any Error)?) {
        let failure = error?.localizedDescription
        Task { @MainActor in self.received(data, failure) }
    }
}

/// Стены, проёмы и мебель как отдельные объекты.
enum RoomItems {
    static func items(_ room: CapturedRoom) -> [ItemBody] {
        // RoomPlan толщину стен не измеряет: 10 см условные, об этом пишем в заметке
        var walls = room.walls.compactMap { surface($0, "walls", "Стена", 0.1) }
        for i in walls.indices where walls[i].kind == "box" { walls[i].note = "Толщина условная, 10 см. Нужен замер." }
        return walls
            + room.doors.compactMap { surface($0, "openings", "Дверь", 0.12) }
            + room.windows.compactMap { surface($0, "openings", "Окно", 0.12) }
            + room.openings.compactMap { surface($0, "openings", "Проём", 0.12) }
            + room.objects.compactMap { body($0.transform, $0.dimensions, "furniture", title($0.category), 0.02, simple: true) }
    }

    private static func surface(_ s: CapturedRoom.Surface, _ layer: String, _ name: String, _ depth: Double) -> ItemBody? {
        body(s.transform, s.dimensions, layer, name, depth, simple: s.curve == nil && rectangle(s.polygonCorners))
    }

    /// Прямоугольник проверяем по сторонам и диагоналям: так неважно, в каких координатах заданы углы.
    private static func rectangle(_ c: [simd_float3]) -> Bool {
        if c.isEmpty { return true }
        guard c.count == 4 else { return false }
        func same(_ a: Float, _ b: Float) -> Bool { abs(a - b) < 0.03 }
        return same(simd_distance(c[0], c[1]), simd_distance(c[2], c[3]))
            && same(simd_distance(c[1], c[2]), simd_distance(c[3], c[0]))
            && same(simd_distance(c[0], c[2]), simd_distance(c[1], c[3]))
    }

    private static func body(_ t: simd_float4x4, _ d: simd_float3, _ layer: String, _ name: String,
                             _ depth: Double, simple: Bool) -> ItemBody? {
        let up = simd_normalize(SIMD3<Float>(t.columns.1.x, t.columns.1.y, t.columns.1.z))
        let vertical = simd_dot(up, SIMD3<Float>(0, 1, 0)) > 0.999
        var p = t.origin
        let w = Double(d.x), h = Double(d.y)
        guard p.allSatisfy(\.isFinite) else { return nil }
        guard w.isFinite, h.isFinite, d.z.isFinite, t.yaw.isFinite, simple, vertical, w > 0.01, h > 0.01 else {
            // дугу, скос и наклон коробкой не подменяем: форма есть в самом скане
            return ItemBody(kind: "point", layer: "notes", name: "\(name): сложная форма",
                            note: "Простая коробка не подходит. Точная форма есть в скане, размеры нужно проверить.",
                            geometry: Geometry(position: p))
        }
        p[1] -= h / 2   // на сайте положение объёма: центр низа
        return ItemBody(kind: "box", layer: layer, name: name,
                        geometry: Geometry(position: p, size: [w, h, max(Double(d.z), depth)], yaw: t.yaw),
                        src: ["length": "scan", "height": "scan", "place": "scan",
                              "depth": layer == "furniture" && Double(d.z) >= depth ? "scan" : "guess"])
    }

    private static func title(_ c: CapturedRoom.Object.Category) -> String {
        switch c {
        case .storage: return "Шкаф"
        case .refrigerator: return "Холодильник"
        case .stove: return "Плита"
        case .bed: return "Кровать"
        case .sink: return "Раковина"
        case .washerDryer: return "Стиральная машина"
        case .toilet: return "Унитаз"
        case .bathtub: return "Ванна"
        case .oven: return "Духовка"
        case .dishwasher: return "Посудомойка"
        case .table: return "Стол"
        case .sofa: return "Диван"
        case .chair: return "Стул"
        case .fireplace: return "Камин"
        case .television: return "Телевизор"
        case .stairs: return "Лестница"
        @unknown default: return "Предмет"
        }
    }
}

struct RoomContainer: UIViewRepresentable {
    let model: RoomModel
    func makeUIView(context: Context) -> RoomCaptureView { model.view }
    func updateUIView(_ view: RoomCaptureView, context: Context) {}
}

struct RoomScanScreen: View {
    let saved: (String) -> Void
    @StateObject private var model = RoomModel()
    @EnvironmentObject private var drafts: Drafts
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var leaving = false

    var body: some View {
        ZStack {
            RoomContainer(model: model).ignoresSafeArea()
            if model.phase == .scanning, let recorder = model.recorder {
                LiveChrome(recorder: recorder, video: model.video, pins: model.pins, items: model.liveItems, advice: model.coach,
                           close: { leaving = true }) { model.finishRoom() }
            } else if model.blocked {
                CameraBlocked { dismiss() }
            } else if model.phase == .failed {
                CaptureStatus(title: "Съёмка не сохранилась", detail: model.notice, retry: { Task { await model.store() } },
                              leaveTitle: "Выйти, фото и отметки останутся", leave: { dismiss() })
            } else if model.phase == .stopping || model.phase == .saved {
                CaptureStatus(title: "Сохраняю съёмку", detail: model.notice, busy: true,
                              leaveTitle: "Выйти, запись продолжится", leave: model.slow ? { dismiss() } : nil)
            }
        }
        .onAppear { model.start(drafts) }
        .onDisappear { model.close() }
        .onChange(of: scene) { _, phase in
            switch phase {
            case .background: model.finishRoom("Приложение свернули, съёмка сохранена до этого места.")
            case .inactive: model.away()
            case .active: model.back()
            @unknown default: break
            }
        }
        .onChange(of: model.phase) { _, phase in
            if phase == .saved, let draft = model.draft { saved(draft.id) }
        }
        .confirmLeave($leaving) {
            model.discard = true
            dismiss()
        }
    }
}
#endif
