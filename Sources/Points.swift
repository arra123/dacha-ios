import ARKit
import SwiftUI

struct LineKind: Identifiable, Hashable {
    let id: String
    let name: String
    let diameter: Double
    static let all = [
        LineKind(id: "electric", name: "Кабель", diameter: 10), LineKind(id: "water", name: "Вода", diameter: 25),
        LineKind(id: "sewer", name: "Канализация", diameter: 110), LineKind(id: "heating", name: "Отопление", diameter: 26),
        LineKind(id: "lowcurrent", name: "Интернет", diameter: 8), LineKind(id: "drainage", name: "Дренаж", diameter: 110),
    ]
}

/// Точки ставим якорями ARKit: когда он уточняет карту, якоря сдвигаются вместе с ней.
@MainActor
final class Pins: ObservableObject {
    struct Line {
        let kind: LineKind
        var anchors: [UUID] = []
    }

    @Published private(set) var marks: [(name: String, anchor: UUID)] = []
    @Published private(set) var points: [(kind: PointKind, anchor: UUID)] = []
    @Published private(set) var lines: [Line] = []
    @Published private(set) var current: Line?
    @Published var message = ""
    private var last: [UUID: simd_float4x4] = [:]
    weak var session: ARSession?
    var onAdd: ((ARAnchor, Bool) -> Void)?
    var onRemove: ((UUID) -> Void)?
    /// Отметки изменились: их сразу записывают на диск.
    var onChange: (() -> Void)?
    private var order: [UUID] = []
    var canUndo: Bool { !order.isEmpty }

    private func aim(_ name: String, isMark: Bool) -> UUID? {
        guard let session, let frame = session.currentFrame else {
            message = "Камера ещё не готова"
            return nil
        }
        guard case .normal = frame.camera.trackingState else {
            message = "Двигай телефон медленнее"
            return nil
        }
        let query = frame.raycastQuery(from: CGPoint(x: 0.5, y: 0.5), allowing: .estimatedPlane, alignment: .any)
        guard let hit = session.raycast(query).first else {
            message = "Наведи кружок на поверхность"
            return nil
        }
        let eye = frame.camera.transform.columns.3, p = hit.worldTransform.columns.3
        guard simd_distance(SIMD3(eye.x, eye.y, eye.z), SIMD3(p.x, p.y, p.z)) < 5 else {
            message = "Подойди ближе, до 5 метров"
            return nil
        }
        let anchor = ARAnchor(name: name, transform: hit.worldTransform)
        session.add(anchor: anchor)
        last[anchor.identifier] = anchor.transform
        onAdd?(anchor, isMark)
        message = ""
        return anchor.identifier
    }

    func addMark(_ name: String) {
        let name = markName(name)
        guard !name.isEmpty else { return }
        guard !marks.contains(where: { $0.name == name }) else {
            message = "Точка \(name) уже отмечена"
            return
        }
        if let id = aim(name, isMark: true) {
            marks.append((name, id))
            added(id, "Метка \(name) поставлена")
        }
    }

    /// Розетка, кран и прочее в центре экрана.
    func add(_ kind: PointKind) {
        if let id = aim(kind.name, isMark: false) {
            points.append((kind, id))
            added(id, "Отмечено: \(kind.name)")
        }
    }

    private func added(_ id: UUID, _ text: String) {
        order.append(id)
        message = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onChange?()
    }

    func undoLast() {
        guard let id = order.popLast() else { return }
        points.removeAll { $0.anchor == id }
        marks.removeAll { $0.anchor == id }
        drop(id)
        message = "Последняя отметка убрана"
        onChange?()
    }

    func start(_ kind: LineKind) { current = Line(kind: kind) }

    func addPoint() {
        if let id = aim("line", isMark: false) { current?.anchors.append(id) }
    }

    func undoPoint() {
        if let id = current?.anchors.popLast() { drop(id) }
    }

    func finishLine() {
        guard let line = current else { return }
        if line.anchors.count >= 2 { lines.append(line) } else { line.anchors.forEach(drop) }
        current = nil
    }

    private func drop(_ id: UUID) {
        if let a = session?.currentFrame?.anchors.first(where: { $0.identifier == id }) { session?.remove(anchor: a) }
        last[id] = nil
        onRemove?(id)
    }

    /// Запоминаем уточнённые координаты, вызывать перед остановкой съёмки.
    func freeze() {
        finishLine()
        for a in session?.currentFrame?.anchors ?? [] where last[a.identifier] != nil { last[a.identifier] = a.transform }
    }

    var savedMarks: [Mark] {
        marks.compactMap { m in last[m.anchor].map { Mark(name: m.name, position: $0.origin) } }
    }

    var savedLines: [ItemBody] {
        points.compactMap { p in
            last[p.anchor].map { ItemBody(kind: "point", layer: p.kind.layer, name: p.kind.name, geometry: Geometry(position: $0.origin)) }
        } + lines.map { line in
            ItemBody(kind: "line", layer: line.kind.id, name: line.kind.name,
                     geometry: Geometry(points: line.anchors.compactMap { last[$0]?.origin }), diameter: line.kind.diameter,
                     src: ["points": "scan", "diameter": "guess"])
        }
    }
}

