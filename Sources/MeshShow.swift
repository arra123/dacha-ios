#if !targetEnvironment(simulator)
import ARKit
import Combine
import Metal
import RealityKit
import UIKit

/// Показывает, что уже снято: полупрозрачная бирюзовая поверхность с чёткими рёбрами.
/// Только читает готовые якоря сетки. Настройки съёмки, делегат и запись не трогает.
/// При любой ошибке сам отключается и включает стандартную сетку Apple.
@MainActor
final class MeshShow {
    /// false: всегда стандартная сетка Apple, как в 0.6.6.
    static let enabled = true

    @MainActor
    private final class Tile {
        let center: SIMD3<Float>, count: Int, front: ModelEntity, back: ModelEntity?
        var level = ShowLevel.hidden

        init(center: SIMD3<Float>, count: Int, front: ModelEntity, back: ModelEntity?) {
            self.center = center
            self.count = count
            self.front = front
            self.back = back
        }
    }

    @MainActor
    private final class Patch {
        var item: ShowItem
        var move: ShowMove
        var box: ShowBox?
        /// Грубая сетка: из неё показываем снятое после сброса.
        var coarse = ShowMesh()
        var tiles: [Tile] = []
        let front = Entity(), back = Entity()

        init(key: UUID, move: ShowMove) {
            item = ShowItem(key: key)
            self.move = move
        }
    }

    private weak var view: ARView?
    private var busy: () -> Bool = { false }
    private var root: AnchorEntity?
    private let fronts = Entity(), backs = Entity()
    private var paints: [UnlitMaterial] = []
    private var patches: [UUID: Patch] = [:]
    private var updates: (any Cancellable)?
    private var loading: [UUID: AnyCancellable] = [:]
    private var pace = ShowPace()
    private var checkedAt: TimeInterval = 0
    private var jobAt: TimeInterval?        // когда начали строить, nil: сейчас ничего не строим
    private var jobEnded: TimeInterval = 0
    private var epoch = 0                   // меняется при сбросе сетки и остановке: старый результат не берём
    private var failures = 0
    private var pulse = 1.0 / 60
    private var retired: Set<UUID> = []
    private var retiredUntil: TimeInterval = 0

    init(view: ARView) { self.view = view }

    /// busy: сейчас сетка пишется на диск. В это время новые куски не строим.
    func start(busy: @escaping () -> Bool) {
        guard let view, root == nil else { return }
        guard Self.enabled else { return standard() }
        do { paints = try Self.makePaints() } catch { return standard() }
        self.busy = busy
        let root = AnchorEntity(world: SIMD3<Float>(0, 0, 0))
        root.addChild(fronts)
        root.addChild(backs)
        view.scene.addAnchor(root)
        self.root = root
        updates = view.scene.subscribe(to: SceneEvents.Update.self) { [weak self] event in
            MainActor.assumeIsolated { self?.frame(event.deltaTime) }
        }
    }

    func stop() {
        epoch += 1
        updates?.cancel()
        updates = nil
        for patch in patches.values { unload(patch) }
        patches = [:]
        if let root { view?.scene.removeAnchor(root) }
        root = nil
        paints = []
    }

    func memoryWarning() {
        guard root != nil else { return }
        pace.memoryWarning(CACurrentMediaTime())
        tick(CACurrentMediaTime(), build: false)   // дальнее освобождаем сразу
    }

    /// Сетку сейчас сбросят. Уже снятое остаётся на экране, пока новая сетка его не накроет.
    func keep() {
        guard root != nil, let view else { return }
        epoch += 1
        jobAt = nil
        retired = Set((view.session.currentFrame?.anchors ?? []).compactMap { $0 is ARMeshAnchor ? $0.identifier : nil })
        retired.formUnion(patches.values.filter { !$0.item.kept }.map { $0.item.key })
        let now = CACurrentMediaTime()
        retiredUntil = now + 2
        var next: [UUID: Patch] = [:]
        for patch in patches.values {
            if !patch.item.kept {
                guard patch.coarse.count > 0 else {
                    unload(patch)
                    continue
                }
                // новый номер: ARKit может дать новому якорю прежний
                patch.item.key = UUID()
                patch.item.kept = true
                patch.item.dirty = patch.item.loaded   // подробную замениваем грубой, она легче
                patch.item.builtAt = now
            }
            next[patch.item.key] = patch
        }
        patches = next
        let eye = view.cameraTransform.translation
        let old = patches.values.map { (key: $0.item.key, distance: self.distance($0, eye) ?? 0, count: $0.coarse.count) }
        for key in ShowPlan.forget(old) { remove(key) }
    }

    /// Метка видна и за поверхностью, как раньше.
    static func pin(_ color: UIColor) -> UnlitMaterial {
        var material = UnlitMaterial(color: color)
        if #available(iOS 18.0, *), enabled {
            material.blending = .transparent(opacity: 1.0)   // прозрачное рисуется после скрывающей сетки
            material.readsDepth = false
        }
        return material
    }

    // MARK: Внутри

    private func standard() {
        stop()
        view?.debugOptions.insert(.showSceneUnderstanding)
    }

    private static func makePaints() throws -> [UnlitMaterial] {
        let n = ShowPaint.size
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = CGDataProvider(data: Data(ShowPaint.pixels()) as CFData),
              let image = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw AppError("Рисунок сетки не создан") }
        let options = TextureResource.CreateOptions(semantic: PhysicallyBasedMaterial.Opacity.textureSemantic,
                                                    mipmapsMode: .allocateAndGenerateAll)
        let texture = try TextureResource.generate(from: image, withName: nil, options: options)
        return [ShowLevel.near, .middle, .far].map { level in
            var material = UnlitMaterial(color: UIColor(red: 0, green: 0.9, blue: 0.85, alpha: 1))
            material.blending = .transparent(opacity: .init(scale: level.opacity, texture: PhysicallyBasedMaterial.Texture(texture)))
            return material
        }
    }

    private func frame(_ seconds: TimeInterval) {
        guard let view, root != nil else { return }
        // Скрывающую копию отодвигаем от камеры на 2%. На экране она остаётся на том же месте,
        // но не спорит по глубине с самой сеткой и закрывает то, что позади.
        let eye = view.cameraTransform.translation, far: Float = 1.02
        backs.transform = Transform(scale: SIMD3<Float>(repeating: far), rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
                                    translation: eye * (1 - far))
        let now = CACurrentMediaTime()
        pulse += (min(seconds, 0.5) - pulse) * 0.01
        if pulse > 1.0 / 20 { pace.slow(now) }
        if now - checkedAt >= 0.2 { tick(now, build: true) }
    }

    private func tick(_ now: TimeInterval, build: Bool) {
        guard let view else { return }
        checkedAt = now
        if let jobAt, now - jobAt > 5 {
            pace.slow(now)
            if now - jobAt > 20 { return standard() }   // RealityKit не ответил
        }
        let heat: Int
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: heat = 0
        case .fair: heat = 1
        case .serious: heat = 2
        case .critical: heat = 3
        @unknown default: heat = 2
        }
        pace.update(heat: heat, free: Int(os_proc_available_memory()), now: now)
        let mode = pace.mode

        guard let all = view.session.currentFrame?.anchors else { return }
        if now > retiredUntil { retired = [] }
        var live: [UUID: ARMeshAnchor] = [:]
        for case let anchor as ARMeshAnchor in all where !retired.contains(anchor.identifier) { live[anchor.identifier] = anchor }
        for patch in Array(patches.values) where !patch.item.kept && live[patch.item.key] == nil { remove(patch.item.key) }
        for (key, anchor) in live {
            let move = Self.move(anchor.transform)
            let patch = patches[key] ?? Patch(key: key, move: move)
            patches[key] = patch
            patch.item.raw = anchor.geometry.faces.count
            if patch.move != move {   // ARKit уточнил место: сдвигаем, перестраивать не нужно
                patch.move = move
                place(patch)
            }
        }

        let eye = view.cameraTransform.translation
        for patch in patches.values { patch.item.distance = distance(patch, eye) }
        let wanted = ShowPlan.wanted(patches.values.map { $0.item }, mode)
        for patch in patches.values where patch.item.loaded && !wanted.contains(patch.item.key) { unload(patch) }
        paint(eye, mode)

        guard build, jobAt == nil, now - jobEnded >= mode.gap, !busy(),
              let key = ShowPlan.next(patches.values.map { $0.item }, wanted: wanted, mode: mode, now: now),
              let patch = patches[key] else { return }
        make(patch, live[key], mode, now)
    }

    private func paint(_ eye: SIMD3<Float>, _ mode: ShowMode) {
        var near: [(tile: Tile, level: ShowLevel, distance: Float)] = []
        for patch in patches.values where patch.item.loaded {
            let p = patch.move.local(eye)
            for tile in patch.tiles {
                let d = tile.center - p, distance = (d * d).sum().squareRoot()
                let level = ShowLevel.at(distance, radius: mode.radius, was: tile.level)
                if level == .hidden { set(tile, .hidden) } else { near.append((tile, level, distance)) }
            }
        }
        let shown = ShowPlan.visible(near.map { ($0.distance, $0.tile.count, $0.tile.level != .hidden) }, limit: mode.limit)
        for (n, item) in near.enumerated() { set(item.tile, shown.contains(n) ? item.level : .hidden) }
    }

    private func set(_ tile: Tile, _ level: ShowLevel) {
        guard tile.level != level else { return }
        tile.level = level
        tile.front.isEnabled = level != .hidden
        tile.back?.isEnabled = level != .hidden
        if level.rawValue < paints.count { tile.front.model?.materials = [paints[level.rawValue]] }
    }

    private func distance(_ patch: Patch, _ eye: SIMD3<Float>) -> Float? { patch.box?.distance(patch.move.local(eye)) }

    private func place(_ patch: Patch) {
        let m = patch.move
        let t = Transform(matrix: simd_float4x4(SIMD4<Float>(m.x, 0), SIMD4<Float>(m.y, 0), SIMD4<Float>(m.z, 0), SIMD4<Float>(m.t, 1)))
        patch.front.transform = t
        patch.back.transform = t
    }

    private func unload(_ patch: Patch) {
        patch.front.children.removeAll()
        patch.back.children.removeAll()
        patch.front.removeFromParent()
        patch.back.removeFromParent()
        patch.tiles = []
        patch.item.loaded = false
    }

    private func remove(_ key: UUID) {
        if let patch = patches.removeValue(forKey: key) { unload(patch) }
    }

    private static func move(_ m: simd_float4x4) -> ShowMove {
        func cut(_ c: SIMD4<Float>) -> SIMD3<Float> { SIMD3<Float>(c.x, c.y, c.z) }
        return ShowMove(x: cut(m.columns.0), y: cut(m.columns.1), z: cut(m.columns.2), t: cut(m.columns.3))
    }

    // MARK: Построение

    /// Якорь и сохранённые сетки в фоне только читаем, как при записи .ply.
    private struct Job: @unchecked Sendable {
        let anchor: ARMeshAnchor?
        let coarse: ShowMesh
        let move: ShowMove
        let mode: ShowMode
        let eye: SIMD3<Float>
        let kept: [(key: UUID, mesh: ShowMesh, move: ShowMove, box: ShowBox)]
    }

    private struct Built: @unchecked Sendable {
        var box: ShowBox?
        var coarse = ShowMesh()
        var count = 0
        var tiles: [(center: SIMD3<Float>, count: Int, mesh: MeshDescriptor)] = []
        var cuts: [(key: UUID, mesh: ShowMesh)] = []
    }

    private func make(_ patch: Patch, _ anchor: ARMeshAnchor?, _ mode: ShowMode, _ now: TimeInterval) {
        guard let view, patch.item.kept || anchor != nil else { return }
        let key = patch.item.key, raw = patch.item.raw, mark = epoch
        let kept = patch.item.kept ? [] : patches.values.compactMap { p in
            p.item.kept ? p.box.map { (key: p.item.key, mesh: p.coarse, move: p.move, box: $0) } : nil
        }
        let job = Job(anchor: patch.item.kept ? nil : anchor, coarse: patch.coarse, move: patch.move, mode: mode,
                      eye: view.cameraTransform.translation, kept: kept)
        jobAt = now
        patch.item.builtAt = now
        // и сам запрос фоновый: ждущая задача поднимает важность той, которую ждёт
        Task(priority: .utility) { [weak self] in
            do {
                let built = try await Task.detached(priority: .utility) { try Self.build(job) }.value
                var meshes: [MeshResource] = []
                for tile in built.tiles {
                    guard let self, self.epoch == mark else { return }
                    meshes.append(try await self.load(tile.mesh))
                }
                self?.done(key, raw, mark, built, meshes, now)
            } catch { self?.failed(mark) }
        }
    }

    private func load(_ mesh: MeshDescriptor) async throws -> MeshResource {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<MeshResource, any Error>) in
            var waiting: CheckedContinuation<MeshResource, any Error>? = done
            // способ для iOS 18 (init(from:) async) не берём: на iOS 17 с ним приложение может не запуститься
            let id = UUID()
            // не отменяем: отменённая загрузка не ответила бы никогда
            loading[id] = MeshResource.generateAsync(from: [mesh]).receive(on: DispatchQueue.main).sink { [weak self] end in
                switch end {
                case .failure(let error): waiting?.resume(throwing: error)
                case .finished: waiting?.resume(throwing: AppError("Сетка не построена"))
                }
                waiting = nil
                self?.loading[id] = nil
            } receiveValue: { mesh in
                waiting?.resume(returning: mesh)
                waiting = nil
            }
        }
    }

    private func failed(_ mark: Int) {
        guard mark == epoch, root != nil else { return }
        jobAt = nil
        jobEnded = CACurrentMediaTime()
        failures += 1
        if failures >= 3 { standard() }
    }

    private func done(_ key: UUID, _ raw: Int, _ mark: Int, _ built: Built, _ meshes: [MeshResource], _ started: TimeInterval) {
        guard mark == epoch, root != nil, let view else { return }
        let now = CACurrentMediaTime()
        jobAt = nil
        jobEnded = now
        failures = 0
        if now - started > 1 { pace.slow(now) }
        for cut in built.cuts {
            guard let old = patches[cut.key] else { continue }
            if cut.mesh.count == 0 { remove(cut.key) } else {
                old.coarse = cut.mesh
                old.item.dirty = true
            }
        }
        guard let patch = patches[key] else { return }
        if !patch.item.kept {
            patch.item.builtRaw = raw
            patch.coarse = built.coarse
            patch.box = built.box
        }
        patch.item.dirty = false
        patch.item.cost = built.count
        // новое ставим вместо старого сразу, в одном кадре: сетка не мигает
        unload(patch)
        guard !meshes.isEmpty else { return }
        place(patch)
        for (tile, mesh) in zip(built.tiles, meshes) {
            let front = ModelEntity(mesh: mesh, materials: [paints[0]])
            front.isEnabled = false
            patch.front.addChild(front)
            var back: ModelEntity?
            if #available(iOS 18.0, *) {   // на iOS 17 скрывающая сетка закрыла бы и метки, поэтому там её нет
                let entity = ModelEntity(mesh: mesh, materials: [OcclusionMaterial()])
                entity.isEnabled = false
                patch.back.addChild(entity)
                back = entity
            }
            patch.tiles.append(Tile(center: tile.center, count: tile.count, front: front, back: back))
        }
        fronts.addChild(patch.front)
        backs.addChild(patch.back)
        patch.item.loaded = true
        paint(view.cameraTransform.translation, pace.mode)
    }

    private nonisolated static func build(_ job: Job) throws -> Built {
        var out = Built()
        let mode = job.mode, mesh: ShowMesh
        if let anchor = job.anchor {
            mesh = try read(anchor).fitted(mode.cell, limit: mode.anchorLimit)
            out.coarse = mode.cell < ShowPlan.keepCell ? mesh.fitted(ShowPlan.keepCell, limit: .max) : mesh
            out.box = ShowBox(mesh.points)
            if let box = out.box?.moved(job.move) {
                let close = job.kept.filter { box.touches($0.box.moved($0.move), gap: 0.2) }
                if !close.isEmpty {
                    let cover = ShowCover(mesh, job.move)
                    for old in close {
                        if let left = cover.cut(old.mesh, old.move) { out.cuts.append((old.key, left)) }
                    }
                }
            }
        } else {
            mesh = job.coarse
            out.box = ShowBox(mesh.points)
        }
        out.count = mesh.count
        // далеко: запоминаем грубую сетку, видеокарту не занимаем
        guard let box = out.box, box.distance(job.move.local(job.eye)) <= mode.radius + 1.4 else { return out }
        out.tiles = mesh.tiles().map { tile in
            var mesh = MeshDescriptor(name: "scan")
            mesh.positions = MeshBuffers.Positions(tile.corners)
            mesh.textureCoordinates = MeshBuffers.TextureCoordinates((0..<tile.corners.count).map { ShowPaint.corners[$0 % 3] })
            mesh.primitives = .triangles((0..<tile.corners.count).map { UInt32($0) })
            return (tile.center, tile.count, mesh)
        }
        return out
    }

    private nonisolated static func read(_ anchor: ARMeshAnchor) throws -> ShowMesh {
        let vertices = anchor.geometry.vertices, faces = anchor.geometry.faces
        let normals = anchor.geometry.normals
        guard vertices.format == .float3, faces.indexCountPerPrimitive == 3, faces.bytesPerIndex == 4,
              vertices.offset + vertices.stride * vertices.count <= vertices.buffer.length,
              faces.count * 12 <= faces.buffer.length else { throw AppError("Неизвестный вид сетки") }
        var mesh = ShowMesh()
        mesh.points = vectors(vertices)
        mesh.faces = Array(UnsafeBufferPointer(start: faces.buffer.contents().assumingMemoryBound(to: UInt32.self), count: faces.count * 3))
        guard mesh.faces.allSatisfy({ $0 < vertices.count }) else { throw AppError("Сетка повреждена") }
        if normals.format == .float3, normals.offset + normals.stride * normals.count <= normals.buffer.length { mesh.face(vectors(normals)) }
        return mesh
    }

    private nonisolated static func vectors(_ source: ARGeometrySource) -> [SIMD3<Float>] {
        let base = source.buffer.contents().advanced(by: source.offset)
        return (0..<source.count).map { i in
            let p = base.advanced(by: i * source.stride).assumingMemoryBound(to: Float.self)
            return SIMD3<Float>(p[0], p[1], p[2])
        }
    }
}
#endif
