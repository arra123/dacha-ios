import SceneKit
import SwiftUI

/// Названия с номерами, те же, что в списке размеров.
func numberedNames(_ items: [ItemBody]) -> [String] {
    var count: [String: Int] = [:]
    return items.map { item in
        let n = (count[item.name] ?? 0) + 1
        count[item.name] = n
        return "\(item.name) \(n)"
    }
}

struct RoomScene: UIViewRepresentable {
    let items: [ItemBody]
    let first: Int?
    let second: Int?
    let inside: Bool
    let tapped: (Int?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(items, tapped) }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = UIColor(white: 0.95, alpha: 1)
        view.antialiasingMode = .multisampling4X
        view.scene = context.coordinator.scene
        view.delegate = context.coordinator.facing
        view.rendersContinuously = false
        view.pointOfView = context.coordinator.camera
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.maximumVerticalAngle = 89
        view.defaultCameraController.minimumVerticalAngle = 5
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap)))
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan))
        view.addGestureRecognizer(pan)
        context.coordinator.look = pan
        context.coordinator.move(view, inside: false)
        view.accessibilityIdentifier = "scene"
        view.isAccessibilityElement = true
        view.accessibilityLabel = "Модель комнаты"
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.tapped = tapped
        context.coordinator.highlight(first, second)
        if context.coordinator.inside != inside { context.coordinator.move(view, inside: inside) }
    }

    @MainActor
    final class Coordinator: NSObject {
        let scene = SCNScene()
        let camera = SCNNode()
        var tapped: (Int?) -> Void
        weak var look: UIPanGestureRecognizer?
        private(set) var inside = false
        private var nodes: [Int: SCNNode] = [:]
        private var paint: [Int: [(SCNMaterial, Any?)]] = [:]
        private(set) var facing = Facing([])
        private var segments: [ItemBody] = []
        private var start: (eye: SCNVector3, look: SCNVector3)?
        private var middle = SCNVector3Zero
        private var radius: Float = 3
        private var floor: Float = 0

        private let items: [ItemBody]

        init(_ items: [ItemBody], _ tapped: @escaping (Int?) -> Void) {
            self.items = items
            self.tapped = tapped
            super.init()
            camera.camera = SCNCamera()
            camera.camera?.zNear = 0.05
            camera.camera?.zFar = 200
            scene.rootNode.addChildNode(camera)
            build(items)
        }

        private func build(_ items: [ItemBody]) {
            func light(_ type: SCNLight.LightType, _ power: CGFloat, _ angles: SCNVector3 = SCNVector3Zero) {
                let node = SCNNode()
                node.light = SCNLight()
                node.light?.type = type
                node.light?.intensity = power
                node.eulerAngles = angles
                scene.rootNode.addChildNode(node)
            }
            light(.ambient, 620)
            light(.directional, 620, SCNVector3(-1.05, 0.55, 0))
            if let sun = scene.rootNode.childNodes.last?.light {
                sun.castsShadow = true
                sun.shadowMode = .forward
                sun.shadowRadius = 5
                sun.shadowSampleCount = 16
                sun.shadowMapSize = CGSize(width: 2048, height: 2048)
                sun.shadowColor = UIColor(white: 0, alpha: 0.3)
            }
            segments = items.filter { $0.layer == "walls" && $0.kind == "box" }

            let walls = items.filter { $0.layer == "walls" }.compactMap { Distances.solid($0) }
            let all = walls.isEmpty ? items.compactMap { Distances.solid($0) } : walls
            let corners = all.flatMap(\.corners)
            guard let x0 = corners.map(\.x).min(), let x1 = corners.map(\.x).max(),
                  let z0 = corners.map(\.y).min(), let z1 = corners.map(\.y).max(),
                  let bottom = all.map(\.bottom).min(), let top = all.map(\.top).max() else { return }
            floor = Float(bottom)
            middle = SCNVector3((x0 + x1) / 2, (bottom + top) / 2, (z0 + z1) / 2)
            radius = Float(max(1, hypot(x1 - x0, z1 - z0) / 2))

            // пол повёрнут вместе с самой длинной стеной
            let longest = items.filter { $0.layer == "walls" && $0.kind == "box" }
                .max { ($0.geometry.size?.first ?? 0) < ($1.geometry.size?.first ?? 0) }
            let yaw = longest?.geometry.yaw ?? 0
            let us = corners.map { cos(yaw) * $0.x - sin(yaw) * $0.y }, vs = corners.map { sin(yaw) * $0.x + cos(yaw) * $0.y }
            let w = us.max()! - us.min()!, d = vs.max()! - vs.min()!
            let u = (us.max()! + us.min()!) / 2, v = (vs.max()! + vs.min()!) / 2
            let ground = SCNNode(geometry: SCNBox(width: w, height: 0.04, length: d, chamferRadius: 0))
            ground.name = "floor"
            if let m = ground.geometry?.firstMaterial {
                m.diffuse.contents = Furniture.planks
                m.diffuse.wrapS = .repeat
                m.diffuse.wrapT = .repeat
                m.diffuse.contentsTransform = SCNMatrix4MakeScale(Float(w), Float(d), 1)
            }
            ground.position = SCNVector3(cos(yaw) * u + sin(yaw) * v, bottom - 0.02, -sin(yaw) * u + cos(yaw) * v)
            ground.eulerAngles.y = Float(yaw)
            scene.rootNode.addChildNode(ground)

            var parts: [Facing.Part] = []
            for (index, item) in items.enumerated() {
                guard let node = node(item) else { continue }
                node.name = String(index)
                nodes[index] = node
                paint[index] = Self.materials(node).map { ($0, $0.diffuse.contents) }
                scene.rootNode.addChildNode(node)
                if item.layer == "openings", let wall = host(item), let p = item.geometry.position, p.count == 3 {
                    let yaw = wall.geometry.yaw ?? 0, side = inward(wall)
                    parts.append(Facing.Part(node: node, at: simd_float3(Float(p[0]), Float(p[1]), Float(p[2])),
                                             inward: simd_float3(Float(sin(yaw) * side), 0, Float(cos(yaw) * side))))
                }
            }
            facing = Facing(parts)

            // входим у того угла, где меньше мебели, и смотрим через всю комнату
            let solids = items.filter { $0.layer == "furniture" }.compactMap { Distances.solid($0) }
            var best = -Double.infinity
            for a in [-1.0, 0, 1] {
                for b in [-1.0, 0, 1] {
                    let x = u + a * max(0, w / 2 - 0.6), y = v + b * max(0, d / 2 - 0.6)
                    let spot = SIMD2(cos(yaw) * x + sin(yaw) * y, -sin(yaw) * x + cos(yaw) * y)
                    guard Distances.inside(spot, segments) else { continue }
                    let me = Distances.Solid(corners: [spot], bottom: bottom, top: bottom)
                    let free = min(0.8, solids.map { Distances.gap($0, me) }.min() ?? 0.8)
                    let score = free * 4 + hypot(x - u, y - v) - (free < 0.3 ? 10 : 0)
                    if score > best {
                        best = score
                        start = (SCNVector3(spot.x, bottom + 1.55, spot.y),
                                 a == 0 && b == 0 ? SCNVector3(spot.x, bottom + 1.2, spot.y - 1) : SCNVector3(Double(middle.x), bottom + 1.0, Double(middle.z)))
                    }
                }
            }
        }

        private static func materials(_ node: SCNNode) -> [SCNMaterial] {
            (node.geometry?.materials ?? []) + node.childNodes.flatMap { materials($0) }
        }

        /// 1 или -1: куда от стены смотрит комната.
        private func inward(_ wall: ItemBody) -> Double {
            guard let p = wall.geometry.position, p.count == 3 else { return 1 }
            let yaw = wall.geometry.yaw ?? 0
            let toCenter = sin(yaw) * (Double(middle.x) - p[0]) + cos(yaw) * (Double(middle.z) - p[2])
            return Distances.inner(wall, segments) ?? (toCenter >= 0 ? 1 : -1)
        }

        private func host(_ item: ItemBody) -> ItemBody? {
            guard let me = Distances.solid(item) else { return nil }
            func far(_ wall: ItemBody) -> Double {
                let skew = 1 - abs(cos((wall.geometry.yaw ?? 0) - (item.geometry.yaw ?? 0)))
                return (Distances.solid(wall).map { Distances.gap($0, me) } ?? 100) + skew
            }
            return segments.min { far($0) < far($1) }.flatMap { far($0) < 0.4 ? $0 : nil }
        }

        /// Спинкой к ближайшей стене: сам RoomPlan перед и зад предмета не сообщает.
        private func backFlipped(_ p: [Double], _ s: [Double], _ yaw: Double) -> Bool {
            func far(_ side: Double) -> Double {
                let at = SIMD2(p[0] + sin(yaw) * side * s[2] / 2, p[2] + cos(yaw) * side * s[2] / 2)
                let me = Distances.Solid(corners: [at], bottom: p[1], top: p[1])
                return segments.compactMap { Distances.solid($0) }.map { Distances.gap($0, me) }.min() ?? 0
            }
            return far(1) + 0.02 < far(-1)
        }

        private func node(_ item: ItemBody) -> SCNNode? {
            guard let p = item.geometry.position, p.count == 3 else { return nil }
            let node: SCNNode
            if item.kind == "point" {
                let plate = SCNBox(width: 0.12, height: 0.12, length: 0.12, chamferRadius: 0.02)
                plate.firstMaterial?.diffuse.contents = UIColor.systemOrange
                node = SCNNode(geometry: plate)
                node.position = SCNVector3(p[0], p[1], p[2])
                return node
            }
            guard item.kind == "box", let s = item.geometry.size, s.count == 3 else { return nil }
            let yaw = item.geometry.yaw ?? 0
            if item.layer == "walls" {
                // стена видна только изнутри: ближняя к нам не закрывает комнату
                let plane = SCNPlane(width: s[0], height: s[1])
                plane.firstMaterial?.diffuse.contents = UIColor(hex: item.color) ?? UIColor(white: 0.92, alpha: 1)
                plane.firstMaterial?.isDoubleSided = false
                node = SCNNode(geometry: plane)
                node.eulerAngles.y = Float(inward(item) > 0 ? yaw : yaw + .pi)
                node.castsShadow = false
                node.position = SCNVector3(p[0], p[1] + s[1] / 2, p[2])
                // верх стены виден с любой стороны: так понятно, где комната кончается
                let rim = SCNNode(geometry: SCNBox(width: s[0] + 0.05, height: 0.03, length: 0.05, chamferRadius: 0))
                rim.geometry?.firstMaterial?.diffuse.contents = UIColor(white: 0.32, alpha: 1)
                rim.position = SCNVector3(0, s[1] / 2, 0)
                rim.castsShadow = false
                node.addChildNode(rim)
                return node
            }
            if item.layer == "openings" {
                node = Furniture(w: s[0], h: s[1], d: 0.07, color: .white).opening(item.name)
                node.eulerAngles.y = Float(yaw)
            } else {
                let plain: [String: String] = ["Стол": "#b98f63", "Стул": "#a98662", "Шкаф": "#d9cdbb", "Диван": "#8c9aa5",
                                               "Кровать": "#8fa3b5", "Телевизор": "#222222", "Лестница": "#b59a7c"]
                let color = UIColor(hex: item.color) ?? UIColor(hex: plain[item.name]) ?? UIColor(white: 0.93, alpha: 1)
                node = Furniture(w: s[0], h: s[1], d: s[2], color: color).build(item.name)
                node.eulerAngles.y = Float(backFlipped(p, s, yaw) ? yaw + .pi : yaw)
            }
            node.position = SCNVector3(p[0], p[1], p[2])
            return node
        }

        func highlight(_ first: Int?, _ second: Int?) {
            for (index, node) in nodes {
                // красим целиком: свечение поверх цвета искажает его
                for (material, normal) in paint[index] ?? [] {
                    material.diffuse.contents = index == first ? UIColor.systemBlue : index == second ? UIColor.systemGreen : normal
                }
                // выбранная розетка заметнее
                if items[index].kind == "point" {
                    let k: Float = index == first || index == second ? 1.8 : 1
                    node.scale = SCNVector3(k, k, k)
                }
            }
        }

        func move(_ view: SCNView, inside: Bool) {
            self.inside = inside
            view.allowsCameraControl = !inside
            look?.isEnabled = inside
            view.pointOfView = camera
            camera.camera?.projectionDirection = view.bounds.width > view.bounds.height ? .vertical : .horizontal
            camera.camera?.fieldOfView = inside ? 72 : 46
            if inside {
                let from = start ?? (SCNVector3(middle.x, floor + 1.55, middle.z), SCNVector3(middle.x, floor + 1.2, middle.z - 1))
                camera.position = from.eye
                let d = SCNVector3(from.look.x - from.eye.x, from.look.y - from.eye.y, from.look.z - from.eye.z)
                camera.eulerAngles = SCNVector3(atan2(d.y, hypot(d.x, d.z)), atan2(-d.x, -d.z), 0)
            } else {
                camera.position = SCNVector3(middle.x + radius * 1.5, middle.y + radius * 2.6, middle.z + radius * 2)
                camera.look(at: middle)
                view.defaultCameraController.target = middle
            }
        }

        @objc func tap(_ g: UITapGestureRecognizer) {
            guard let view = g.view as? SCNView else { return }
            let hits = view.hitTest(g.location(in: view), options: [.searchMode: SCNHitTestSearchMode.all.rawValue])
            func owner(_ node: SCNNode) -> String? { node.name ?? node.parent.flatMap { owner($0) } }
            if inside, let h = hits.first, owner(h.node) == "floor" { return walk(h.worldCoordinates) }
            // предмет состоит из деталей, повторы убираем
            var found: [Int] = []
            for n in hits.compactMap({ owner($0.node).flatMap { Int($0) } }) where !found.contains(n) { found.append(n) }
            // розетку, окно и дверь рядом со стеной выбираем раньше самой стены
            let wall = found.first.map { items[$0].layer == "walls" } ?? false
            let small = found.prefix(3).first { items[$0].kind == "point" }
            tapped(small ?? (wall ? found.prefix(2).first { items[$0].layer == "openings" } : nil) ?? found.first)
        }

        /// Нажал на пол: переходим туда, если это внутри комнаты.
        private func walk(_ p: SCNVector3) {
            guard Distances.inside(SIMD2(Double(p.x), Double(p.z)), segments) else { return }
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.6
            camera.position = SCNVector3(p.x, floor + 1.55, p.z)
            SCNTransaction.commit()
        }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            let d = g.translation(in: g.view)
            camera.eulerAngles.y += Float(d.x) * 0.005
            camera.eulerAngles.x = max(-1.3, min(1.3, camera.eulerAngles.x + Float(d.y) * 0.005))
            g.setTranslation(.zero, in: g.view)
        }
    }
}

struct RoomScreen: View {
    let id: String
    @EnvironmentObject private var drafts: Drafts
    @EnvironmentObject private var outbox: Outbox
    @EnvironmentObject private var account: Account
    @Environment(\.dismiss) private var dismiss
    @State private var first: Int?
    @State private var second: Int?
    @State private var measuring = false
    @State private var inside = false
    /// Сайт не открылся: показываем комнату, которая есть на телефоне.
    @State private var offline = false
    @State private var sending = false
    @State private var problem = ""
    @State private var renaming = false
    @State private var deleting = false
    @State private var reshoot = false
    @State private var name = ""
    @StateObject private var page = WebPage()
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let draft = drafts.all.first(where: { $0.id == id }) {
            content(draft)
                .navigationTitle(outbox.names[id] ?? draft.title).navigationBarTitleDisplayMode(.inline)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .toolbar { actions(draft) { Image(systemName: "ellipsis.circle") } }
                .toolbar(onSite(draft) ? .hidden : .automatic, for: .navigationBar)
                .fullScreenCover(isPresented: $reshoot) {
                    RoomScanScreen { new in
                        reshoot = false
                        // новая съёмка получает название, прежняя остаётся, пока её не удалят
                        drafts.rename(new, draft.title)
                        dismiss()
                        Task {
                            await drafts.finish(new, outbox: outbox)
                            await outbox.flush(account)
                        }
                    }
                }
                .alert("Название комнаты", isPresented: $renaming) {
                    TextField("Кухня", text: $name)
                    Button("Сохранить") {
                        drafts.rename(id, name)
                        Task { await outbox.rename(id, name.trimmingCharacters(in: .whitespacesAndNewlines), account) }
                    }
                    Button("Отмена", role: .cancel) {}
                }
                .alert("Удалить комнату с телефона?", isPresented: $deleting) {
                    Button("Удалить", role: .destructive) {
                        drafts.remove(id)
                        dismiss()
                    }
                    Button("Отмена", role: .cancel) {}
                } message: {
                    Text(draft.queued == true ? "Отправленное останется на сервере." : "Съёмка ещё не отправлена и пропадёт.")
                }
        }
    }

    private func actions<L: View>(_ draft: ScanDraft, @ViewBuilder label: () -> L) -> some View {
        Menu {
            Button("Переименовать") {
                name = draft.title
                renaming = true
            }
            if draft.layer == "scan", Device.canScan { Button("Переснять") { reshoot = true } }
            Button("Удалить с телефона", role: .destructive) { deleting = true }
        } label: { label() }
        .accessibilityLabel("Действия")
    }

    /// Комната уже на сайте: открываем её во весь экран.
    private func onSite(_ draft: ScanDraft) -> Bool {
        account.invite != nil && !isUITest && !offline && outbox.placed(id) && !drafts.working.contains(id) && draft.queued == true
            && (outbox.rooms.contains(id) || draft.lines.contains { $0.layer == "walls" && $0.kind == "box" })
    }

    @ViewBuilder
    private func content(_ draft: ScanDraft) -> some View {
        if drafts.working.contains(id) {
            CaptureStatus(title: "Собираю комнату", detail: "Считаю размеры и подбираю фото предметов", busy: true)
        } else if draft.queued != true {
            CaptureStatus(title: "Комната ещё не собрана", detail: drafts.errors[id] ?? "Съёмка сохранена на телефоне") {
                Task {
                    await drafts.finish(id, outbox: outbox)
                    await outbox.flush(account, now: true)
                }
            }
        } else if let invite = account.invite, onSite(draft) {
            // скан, план, 3D, размеры и электрика живут на сайте: там их можно менять без обновления приложения
            WebModel(invite: invite, name: account.name, simple: true, real: id, page: page) { _ in offline = true }
                .id(outbox.reals.contains(id)).ignoresSafeArea()
                .overlay(alignment: .top) {
                    VStack(spacing: 8) {
                        HStack {
                            MapButton(icon: "chevron.left", label: "Назад") { page.back { dismiss() } }
                            Spacer()
                            actions(draft) { MapCircle(icon: "ellipsis") }
                        }
                        .padding(.horizontal, 16)
                        sendingLine
                    }
                    .padding(.top, 8)
                }
        } else if draft.lines.isEmpty {
            CaptureStatus(title: draft.layer == "terrain" ? "Участок снят" : "Съёмка готова",
                          detail: outbox.problem(id) ?? outbox.state(id) ?? "Сохранено на сервере")
        } else {
            let extras = outbox.extras[id] ?? []
            let items = draft.lines + extras.map(\.body)
            VStack(spacing: 0) {
                if let warning = draft.warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
                        .lineLimit(3).padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                }
                RoomScene(items: items, first: first, second: second, inside: inside) { pick($0) }
                    .id(items.count * 1000 + extras.reduce(0) { $0 + $1.rev } % 1000)   // предметы изменились: строим комнату заново
                    .frame(minHeight: 180)
                    .overlay(alignment: .topTrailing) {
                        HStack(spacing: 8) {
                            if offline { Button("Обновить") { offline = false } }
                            Button(inside ? "Снаружи" : "Войти") { inside.toggle() }
                        }
                        .buttonStyle(FloatButton()).padding(12)
                    }
                panel(items, extras, own: draft.lines.count)
            }
            .onChange(of: extras.map(\.id)) { _, _ in pick(nil) }
            .task(id: outbox.answers[id]) { await outbox.loadExtra(id, account) }
        }
    }

    /// Что происходит с отправкой, видно и внутри комнаты.
    @ViewBuilder private var sendingLine: some View {
        if let text = outbox.state(id) {
            Text(text).font(.footnote.bold()).foregroundStyle(outbox.problem(id) == nil ? .blue : .red).lineLimit(2)
                .padding(8).frame(maxWidth: .infinity).background(Color(.systemBackground))
        }
    }

    private func pick(_ index: Int?) {
        if measuring, let index, index != first {
            second = index
            measuring = false
        } else {
            first = index
            second = nil
            measuring = false
        }
    }

    private func answer(_ extra: Extra, _ right: Bool) {
        sending = true
        problem = ""
        Task {
            problem = await outbox.resolve(extra, right: right, scan: id, account) ?? ""
            sending = false
        }
    }

    private func details(_ first: Int, _ names: [String], _ items: [ItemBody], _ extra: Extra?) -> some View {
        let between = second.map { Distances.between(items[first], items[$0]) }
        return HStack(alignment: .top, spacing: 12) {
            if second == nil, let photo = extra?.body.photos?.first {
                RemotePhoto(id: photo).frame(width: 128, height: 128).clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("Фото: \(names[first])")
            } else if second == nil, !typeSize.isAccessibilitySize, let image = UIImage(contentsOfFile: drafts.crop(id, first).path) {
                Image(uiImage: image).resizable().scaledToFill().frame(width: 104, height: 128)
                    .clipShape(RoundedRectangle(cornerRadius: 12)).accessibilityLabel("Фото: \(names[first])")
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(second.map { "\(names[first]) → \(names[$0])" } ?? names[first]).font(.headline).lineLimit(2)
                ForEach(between ?? Distances.about(first, items)) { row in
                    HStack {
                        Text(row.name).foregroundStyle(.secondary)
                        Spacer()
                        Text(row.value).monospacedDigit().fontWeight(.semibold)
                    }
                    .font(.subheadline)
                }
            }
        }
    }

    private func panel(_ items: [ItemBody], _ extras: [Extra], own: Int) -> some View {
        let names = numberedNames(items)
        let extra = first.flatMap { extras.indices.contains($0 - own) ? extras[$0 - own] : nil }
        return VStack(alignment: .leading, spacing: 12) {
            if let first, items.indices.contains(first) {
                ViewThatFits(in: .vertical) {
                    details(first, names, items, extra)
                    ScrollView { details(first, names, items, extra) }
                }
                .frame(maxHeight: 250)
                .fixedSize(horizontal: false, vertical: !typeSize.isAccessibilitySize)
                if let extra, extra.unsure, second == nil {
                    HStack(spacing: 10) {
                        Button("Верно") { answer(extra, true) }.tint(.green)
                        Button("Неверно") { answer(extra, false) }.tint(.red)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large).frame(maxWidth: .infinity).disabled(sending)
                    if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
                }
                Button(measuring ? "Выбери второй предмет" : "Расстояние до другого предмета") {
                    second = nil
                    measuring.toggle()
                }
                .buttonStyle(.bordered).tint(measuring ? .blue : .black).frame(maxWidth: .infinity)
            } else {
                Text("Нажми на предмет, стену или розетку").font(.headline)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(items.indices.filter { Distances.solid(items[$0]) != nil }.sorted { rank(items[$0]) < rank(items[$1]) }, id: \.self) { n in
                        Button(names[n]) { pick(n) }
                            .font(.subheadline.weight(.medium)).padding(.horizontal, 14).frame(height: 42)
                            .foregroundStyle(n == first || n == second ? .white : .black)
                            .background(n == first ? Color.blue : n == second ? Color.green : Color(white: 0.93), in: Capsule())
                    }
                }
            }
            Text("Замеры лидара, возможна ошибка в несколько сантиметров").font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).background(Color(.systemBackground))
    }

    private func rank(_ item: ItemBody) -> Int {
        item.kind == "point" ? 0 : item.layer == "furniture" ? 1 : item.layer == "openings" ? 2 : 3
    }
}

/// Фото с сервера. Адрес закрыт ключом, поэтому обычный AsyncImage не подходит.
struct RemotePhoto: View {
    let id: String
    @EnvironmentObject private var account: Account
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color(white: 0.93)
            if let image { Image(uiImage: image).resizable().scaledToFill() } else { ProgressView() }
        }
        .task(id: id) {
            image = nil
            guard let invite = account.invite,
                  let data = try? await API(invite: invite, author: account.name).file(id) else { return }
            image = UIImage(data: data)
        }
    }
}

struct FloatButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).foregroundStyle(.black).lineLimit(1)
            .padding(.horizontal, 18).frame(minHeight: 46)
            .background(.white, in: Capsule()).shadow(color: .black.opacity(0.12), radius: 6)
    }
}
