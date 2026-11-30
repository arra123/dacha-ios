import Foundation
import SwiftUI

/// Запуск из автотеста: демонстрационная комната, без сети и настоящих данных.
let isUITest = ProcessInfo.processInfo.arguments.contains("-uitest")

/// Снятая комната. Лежит на диске с момента съёмки, после отправки остаётся для просмотра.
struct ScanDraft: Codable, Identifiable {
    var id = newID()
    var title: String
    var layer: String
    var created = Date()
    var marks: [Mark]
    var lines: [ItemBody]
    /// Комната обработана: рядом лежит scan.usdz, а стены и мебель уже в lines.
    var processed: Bool?
    /// Всё передано в очередь отправки.
    var queued: Bool?
    /// Фото предметов и цвета подобраны.
    var matched: Bool?
    /// Сколько раз начинали тяжёлый шаг. Пишем до начала: если на нём приложение падает, дальше его пропустим.
    var buildTries: Int?
    var matchTries: Int?
    /// Что пошло не так при съёмке. Показываем человеку, съёмка при этом сохранена.
    var warning: String?
}

let maxTries = 3

/// Сборку нельзя закончить в фоне: продолжим, когда приложение откроют.
struct Later: Error {}

@MainActor
final class Drafts: ObservableObject {
    @Published private(set) var all: [ScanDraft] = []
    @Published private(set) var working = Set<String>()
    @Published private(set) var errors: [String: String] = [:]
    /// Съёмка ещё пишется: собирать и отправлять рано.
    private var held = Set<String>()
    private let root: URL

    init(folder: URL? = nil) {
        let base = folder ?? (isUITest ? FileManager.default.temporaryDirectory.appendingPathComponent(newID())
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
        root = base.appendingPathComponent("drafts", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if isUITest {
            all = [Demo.room]
            return
        }
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        all = dirs.compactMap { dir in
            let known = (try? Data(contentsOf: dir.appendingPathComponent("draft.json")))
                .flatMap { try? JSONDecoder().decode(ScanDraft.self, from: $0) }
            if let known, known.queued == true { return known }
            // съёмка могла оборваться в любой момент: показываем всё, где есть хоть что-то снятое
            let parts = ["room.json", "scan.usdz", "scan.ply", "photos/mesh.ply"]
            let alive = parts.contains { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
                || PhotoPack.count(dir.appendingPathComponent("photos")) > 0 || VideoPack.exists(dir.appendingPathComponent("video"))
            guard alive else { return nil }
            if let known { return known }
            return ScanDraft(id: dir.lastPathComponent, title: "Прерванная съёмка", layer: "scan", marks: [], lines: [])
        }.sorted { $0.created > $1.created }
    }

    func file(_ id: String, _ name: String) -> URL {
        root.appendingPathComponent(id, isDirectory: true).appendingPathComponent(name)
    }

    func photos(_ id: String) -> URL { file(id, "photos") }
    func video(_ id: String) -> URL { file(id, "video") }
    func thumb(_ id: String) -> URL { file(id, "thumb.jpg") }
    func crop(_ id: String, _ index: Int) -> URL { file(id, "crops/\(index).jpg") }

    func hold(_ id: String) { held.insert(id) }
    func release(_ id: String) { held.remove(id) }

    /// Запись во время съёмки: после вылета останутся название и отметки. В списке съёмка пока не видна.
    func checkpoint(_ draft: ScanDraft) {
        try? folder(draft.id)
        try? JSONEncoder().encode(draft).write(to: file(draft.id, "draft.json"), options: .atomic)
    }

    /// Фото на телефоне больше не нужны: сервер подтвердил контрольные суммы всех частей. room.json оставляем.
    func clean(_ outbox: Outbox) {
        for draft in all where draft.queued == true && outbox.delivered.contains(draft.id) {
            try? FileManager.default.removeItem(at: photos(draft.id))
        }
        for draft in all where draft.queued == true && outbox.delivered.contains("\(draft.id)-video") {
            try? FileManager.default.removeItem(at: video(draft.id))
        }
    }

    /// Продолжает прерванную сборку. После ошибки ждём, пока человек нажмёт «Повторить».
    func finishAll(outbox: Outbox) async {
        for draft in all where draft.queued != true && errors[draft.id] == nil { await finish(draft.id, outbox: outbox) }
    }

    func folder(_ id: String) throws {
        try FileManager.default.createDirectory(at: file(id, "x").deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    /// Куда писать сетку. Запись о съёмке появляется только после готового файла.
    func meshFile(_ draft: ScanDraft) throws -> URL {
        try folder(draft.id)
        return file(draft.id, "scan.ply")
    }

    func save(_ draft: ScanDraft) throws {
        try folder(draft.id)
        try JSONEncoder().encode(draft).write(to: file(draft.id, "draft.json"), options: .atomic)
        all = (all.filter { $0.id != draft.id } + [draft]).sorted { $0.created > $1.created }
    }

    func rename(_ id: String, _ title: String) {
        let title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard var draft = all.first(where: { $0.id == id }), !title.isEmpty, !working.contains(id) else { return }
        draft.title = title
        do { try save(draft) } catch { errors[id] = explain(error) }
    }

    func remove(_ id: String) {
        guard !working.contains(id) else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
        all.removeAll { $0.id == id }
        errors[id] = nil
    }

    /// Собирает комнату, подбирает фото предметов и ставит всё в очередь. Любой шаг можно повторить.
    func finish(_ id: String, outbox: Outbox) async {
        guard let first = all.first(where: { $0.id == id }), first.queued != true, !working.contains(id), !held.contains(id) else { return }
        working.insert(id)
        errors[id] = nil
        Awake.on()
        let time = BackgroundTime("finish-scan")
        do { try await prepare(first, outbox) } catch is Later {} catch { errors[id] = explain(error) }
        time.end()
        Awake.off()
        working.remove(id)
    }

    private func prepare(_ first: ScanDraft, _ outbox: Outbox) async throws {
        var draft = first
        let id = draft.id, raw = file(id, "room.json"), usdz = file(id, "scan.usdz"), mesh = file(id, "scan.ply")
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        if draft.processed != true, exists(raw) {
            guard active else { throw Later() }
            do {
                let tries = draft.buildTries ?? 0
                guard tries < maxTries else { throw AppError("приложение несколько раз закрывалось на этом шаге") }
                draft.buildTries = tries + 1
                try save(draft)
                draft.lines = try await RoomBuild.run(raw: raw, usdz: usdz) + draft.lines
            } catch {
                guard active else {
                    draft.buildTries = nil   // свернули, сам шаг не виноват
                    try? save(draft)
                    throw Later()
                }
                // исходные данные и фото всё равно отправим: комнату можно собрать на ПК
                draft.warning = [draft.warning, "Комната не собралась на телефоне: \(explain(error)). Снятое сохранено."]
                    .compactMap { $0 }.joined(separator: " ")
            }
            draft.processed = true
            try save(draft)
        }
        let photos = photos(id), count = PhotoPack.count(photos)
        if count > 0, draft.matched != true {
            guard active else { throw Later() }   // видеокарта в фоне недоступна
            let tries = draft.matchTries ?? 0
            draft.matchTries = tries + 1
            try save(draft)
            // фото предметов полезны, но без них съёмка тоже ценная: ошибка здесь её не останавливает
            let items = draft.lines, crops = file(id, "crops"), thumb = thumb(id)
            let colors = tries >= maxTries ? [:] : await Task.detached(priority: .userInitiated) {
                PhotoMatcher.run(photos: photos, items: items, crops: crops, thumb: thumb)
            }.value
            guard active else {
                draft.matchTries = nil
                try? save(draft)
                throw Later()
            }
            draft.matched = true
            for (index, color) in colors where draft.lines.indices.contains(index) { draft.lines[index].color = color }
            try save(draft)
        }
        let scan = [mesh, usdz].first(where: exists)
        // исходные данные RoomPlan едут вместе с фото: по ним комнату можно пересобрать
        if exists(raw) {
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            let copy = photos.appendingPathComponent("room.json")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: raw, to: copy)
        }
        let extra = PhotoPack.files(photos)
        let film = video(id), filmed = VideoPack.exists(film)
        guard scan != nil || !extra.isEmpty || filmed else { throw AppError("Файл съёмки не найден") }
        if !extra.isEmpty, !outbox.notes.contains(where: { $0.id == "\(id)-photos" }) {
            let folder = file(id, "packs")
            let packs = try await Task.detached(priority: .userInitiated) { try PhotoPack.split(photos, to: folder) }.value
            let text = (draft.layer == "terrain" ? "Участок. " : "") + "Съёмка: \(draft.title). Фото: \(count). Частей архива: \(packs.count). "
                + (scan == nil ? "Без скана." : "Скан: \(id). Система координат у фото и скана общая.")
                + (draft.warning.map { " Предупреждение: \($0)" } ?? "")
            try outbox.addNote(id: "\(id)-photos", title: draft.title, text: text, packs: packs)
            try? FileManager.default.removeItem(at: folder)
        }
        if let text = Sizes.text(draft.title, draft.lines) {
            try outbox.addNote(id: id, title: draft.title, text: text)
        }
        if let scan {
            // отправляем копию: сама комната остаётся на телефоне
            let copy = file(id, "upload.\(scan.pathExtension)")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: scan, to: copy)
            try outbox.add(id: id, title: draft.title, file: copy, layer: draft.layer, marks: draft.marks, children: draft.lines)
            try? FileManager.default.removeItem(at: copy)
        }
        // видео отдельно и последним: комнату начнут собирать, не дожидаясь его. Если с ним ошибка, съёмка всё равно уйдёт
        if filmed, !outbox.notes.contains(where: { $0.id == "\(id)-video" }) {
            let folder = file(id, "film"), title = draft.title
            do {
                let packs = try await Task.detached(priority: .userInitiated) { try VideoPack.split(film, to: folder) }.value
                try outbox.addNote(id: "\(id)-video", title: title, text: "Видео съёмки: \(title). Частей архива: \(packs.count).", packs: packs)
            } catch {
                draft.warning = [draft.warning, "Видео не отправилось: \(explain(error)). Оно осталось на телефоне."].compactMap { $0 }.joined(separator: " ")
            }
            try? FileManager.default.removeItem(at: folder)
        }
        draft.queued = true
        try save(draft)   // фото удалит clean(), когда сервер подтвердит, что всё получил
    }

    private var active: Bool { UIApplication.shared.applicationState != .background }
}

/// Просим у системы время дописать съёмку, если приложение свернули или заблокировали экран.
@MainActor
final class BackgroundTime {
    private var task = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

func scanTitle(_ name: String) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "ru_RU")
    f.dateFormat = "d MMM, HH:mm"
    return "\(name) \(f.string(from: Date()))"
}

enum Demo {
    /// Находка с ПК, которую ещё не подтвердили.
    static let found: [Extra] = {
        let json = #"[{"id":"demo-found","rev":1,"kind":"point","layer":"water","name":"Кран?","status":"built","note":"","geometry":{"position":[1.9,1.05,-0.6]}}]"#
        return (try? JSONDecoder().decode([Extra].self, from: Data(json.utf8))) ?? []
    }()

    static let room: ScanDraft = {
        func box(_ layer: String, _ name: String, _ p: [Double], _ s: [Double], _ yaw: Double = 0, _ color: String? = nil) -> ItemBody {
            ItemBody(kind: "box", layer: layer, name: name, geometry: Geometry(position: p, size: s, yaw: yaw), color: color)
        }
        return ScanDraft(title: "Кухня", layer: "scan", marks: [], lines: [
            box("walls", "Стена", [0, 0, -1.5], [4, 2.6, 0.1], 0, "#e6dfd0"),
            box("walls", "Стена", [0, 0, 1.5], [4, 2.6, 0.1], 0, "#e6dfd0"),
            box("walls", "Стена", [-2, 0, 0], [3, 2.6, 0.1], .pi / 2, "#b9c7b4"),
            box("walls", "Стена", [2, 0, 0], [3, 2.6, 0.1], .pi / 2, "#b9c7b4"),
            box("openings", "Окно", [0.4, 0.9, -1.5], [1.2, 1.3, 0.12]),
            box("openings", "Дверь", [2, 0, 0.5], [0.8, 2.05, 0.12], .pi / 2),
            box("furniture", "Стол", [-1.2, 0, -0.9], [1.2, 0.75, 0.8], 0, "#b98a5a"),
            box("furniture", "Шкаф", [0.9, 0, 1.15], [1.4, 2.1, 0.6], 0, "#8b7560"),
            ItemBody(kind: "point", layer: "electric", name: "Розетка", geometry: Geometry(position: [-1.5, 0.95, -1.45])),
        ], processed: true, queued: true)
    }()
}

/// Системный текст не говорит, какое поле не записалось, поэтому добавляем путь к нему.
func explain(_ error: any Error) -> String {
    func path(_ c: [any CodingKey]) -> String { c.suffix(5).map(\.stringValue).joined(separator: ".") }
    switch error {
    case EncodingError.invalidValue(_, let c): return "запись \(path(c.codingPath)): \(c.debugDescription)"
    case DecodingError.dataCorrupted(let c), DecodingError.typeMismatch(_, let c),
         DecodingError.valueNotFound(_, let c), DecodingError.keyNotFound(_, let c):
        return "чтение \(path(c.codingPath)): \(c.debugDescription)"
    default:
        let e = error as NSError
        return "\(e.localizedDescription) (\(e.domain) \(e.code))"
    }
}
