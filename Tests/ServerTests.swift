import XCTest
@testable import Dacha

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    func add(_ v: Double) { lock.lock(); value = max(value, v); lock.unlock() }
    var last: Double { lock.lock(); defer { lock.unlock() }; return value }
}

/// Полный путь съёмки: настоящая фоновая загрузка на настоящий сервер с временной базой.
/// Сервер запускает сборка (ios-ui.yml), без него проверка пропускается.
@MainActor
final class ServerTests: XCTestCase {
    private var root: URL!
    private var account: Account!

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["DACHA_URL"].flatMap({ URL(string: $0) }), let key = env["DACHA_KEY"] else {
            throw XCTSkip("тестового сервера нет")
        }
        account = Account(invite: Invite(base: url, key: key), name: "Тест")
        root = FileManager.default.temporaryDirectory.appendingPathComponent("server-\(newID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        print("СПОСОБ ОТПРАВКИ: \(Uploader.broken ? "обычный" : "фоновый")")
    }

    private var api: API { API(invite: account.invite!, author: "Тест") }

    /// Съёмка на диске, как после «Готово». Случайные данные не сжимаются, поэтому частей будет несколько.
    private func capture(_ drafts: Drafts, megabytes: Int = 8) throws -> ScanDraft {
        var draft = ScanDraft(title: "Проверка", layer: "scan", marks: [], lines: [
            ItemBody(kind: "box", layer: "walls", name: "Стена", geometry: Geometry(position: [0, 0, 0], size: [4, 2.6, 0.1], yaw: 0)),
            ItemBody(kind: "point", layer: "electric", name: "Розетка", geometry: Geometry(position: [1, 0.3, 0])),
        ])
        draft.processed = true
        draft.matched = true
        let photos = drafts.photos(draft.id)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        for n in 1...9 {
            var bytes = [UInt8](repeating: 0, count: megabytes * 1_000_000)
            arc4random_buf(&bytes, bytes.count)
            try Data(bytes).write(to: photos.appendingPathComponent(String(format: "%04d.jpg", n)))
        }
        try Data(String(repeating: "{}\n", count: 9).utf8).write(to: photos.appendingPathComponent(PhotoPack.list))
        try Data("ply\n".utf8).write(to: drafts.file(draft.id, "scan.ply"))
        try Data("{}".utf8).write(to: drafts.file(draft.id, "room.json"))
        let film = drafts.video(draft.id)
        try FileManager.default.createDirectory(at: film, withIntermediateDirectories: true)
        var bytes = [UInt8](repeating: 0, count: 60_000_000)
        arc4random_buf(&bytes, bytes.count)
        try Data(bytes).write(to: film.appendingPathComponent(VideoPack.video))
        try Data("{}".utf8).write(to: film.appendingPathComponent(VideoPack.info))
        try drafts.save(draft)
        return draft
    }

    private struct Entry: Decodable {
        struct File: Decodable { let id: String; let size: Int }
        let id: String
        let text: String
        let files: [File]
    }

    func testCaptureReachesServerOnce() async throws {
        let drafts = Drafts(folder: root), outbox = Outbox(folder: root)
        let draft = try capture(drafts)
        await drafts.finish(draft.id, outbox: outbox)
        XCTAssertNil(drafts.errors[draft.id])
        XCTAssertEqual(drafts.all.first?.queued, true)
        XCTAssertEqual(outbox.state(draft.id), "Ждёт отправки")
        XCTAssertTrue(FileManager.default.fileExists(atPath: drafts.photos(draft.id).path), "до ответа сервера фото на месте")

        await outbox.flush(account, now: true)
        XCTAssertEqual(outbox.problems, [])
        XCTAssertNil(outbox.state(draft.id), "всё отправлено")
        XCTAssertTrue(outbox.delivered.contains(draft.id))

        let inbox: [Entry] = try await api.get("api/inbox")
        let photos = try XCTUnwrap(inbox.first { $0.id == "\(draft.id)-photos" })
        XCTAssertEqual(photos.files.count, 9, "фото по 8 МБ, в части до 10 МБ")
        XCTAssertGreaterThan(photos.files.map(\.size).reduce(0, +), 72_000_000)
        XCTAssertTrue(photos.text.contains("Фото: 9"))
        let film = try XCTUnwrap(inbox.first { $0.id == "\(draft.id)-video" })
        XCTAssertEqual(film.files.count, 7, "60 МБ по 10 МБ и описание")
        XCTAssertTrue(outbox.delivered.contains("\(draft.id)-video"))
        XCTAssertTrue(inbox.contains { $0.id == draft.id })
        let before: Changes = try await api.get("api/changes")
        XCTAssertEqual(before.items.filter { $0.id.hasPrefix(draft.id) && !$0.deleted }.count, 3, "скан, стена и розетка")

        // повтор ничего не добавляет
        await drafts.finish(draft.id, outbox: outbox)
        await outbox.flush(account, now: true)
        let after: Changes = try await api.get("api/changes")
        XCTAssertEqual(before.rev, after.rev)

        // фото можно убрать только после подтверждения, исходные данные RoomPlan остаются
        drafts.clean(outbox)
        XCTAssertFalse(FileManager.default.fileExists(atPath: drafts.photos(draft.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: drafts.video(draft.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: drafts.file(draft.id, "room.json").path))
        XCTAssertEqual(Drafts(folder: root).all.map(\.id), [draft.id], "после перезапуска комната на месте")
    }

    /// Ответ сервера потерялся: файл уже там, отправка должна спокойно закончиться.
    func testRepeatedUploadIsFine() async throws {
        let file = root.appendingPathComponent("big.zip"), id = newID()
        var bytes = [UInt8](repeating: 0, count: 25_000_000)
        arc4random_buf(&bytes, bytes.count)
        try Data(bytes).write(to: file)
        for _ in 0..<3 { try await api.upload(file, id: id, name: "big.zip") { _ in } }
        // другой файл под тем же номером заметим и не примем за отправленный
        try Data("другой".utf8).write(to: file)
        do {
            try await api.upload(file, id: id, name: "big.zip") { _ in }
            XCTFail("чужой файл принят за свой")
        } catch { XCTAssertTrue(error is AppError) }
    }

    /// Связи нет, приложение перезапустили, связь появилась: съёмка доходит.
    func testOfflineThenRestart() async throws {
        let drafts = Drafts(folder: root), first = Outbox(folder: root)
        let draft = try capture(drafts, megabytes: 1)
        await drafts.finish(draft.id, outbox: first)
        let wrong = Account(invite: Invite(base: account.invite!.base, key: "не тот ключ, его сервер отклонит"), name: "Тест")
        await first.flush(wrong, now: true)
        XCTAssertFalse(first.problems.isEmpty)
        XCTAssertFalse(first.delivered.contains(draft.id))
        drafts.clean(first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: drafts.photos(draft.id).path), "неотправленные фото не удаляем")

        let second = Outbox(folder: root)
        XCTAssertEqual(second.state(draft.id), "Ждёт отправки")
        await second.flush(account, now: true)
        XCTAssertEqual(second.problems, [])
        XCTAssertTrue(second.delivered.contains(draft.id))
    }

    /// Сборка комнаты трижды роняла приложение: пропускаем её, а фото и исходные данные всё равно доходят.
    func testCrashingStepDoesNotLockTheCapture() async throws {
        let drafts = Drafts(folder: root), outbox = Outbox(folder: root)
        var draft = try capture(drafts, megabytes: 1)
        try FileManager.default.removeItem(at: drafts.file(draft.id, "scan.ply"))
        draft.processed = nil
        draft.matched = nil
        draft.buildTries = maxTries
        draft.matchTries = maxTries
        try drafts.save(draft)
        await Drafts(folder: root).finishAll(outbox: outbox)   // как после перезапуска
        let after = try XCTUnwrap(Drafts(folder: root).all.first)
        XCTAssertEqual(after.queued, true)
        XCTAssertTrue(after.warning?.contains("несколько раз закрывалось") ?? false, after.warning ?? "нет предупреждения")
        await outbox.flush(account, now: true)
        XCTAssertEqual(outbox.problems, [])
        XCTAssertTrue(outbox.delivered.contains(draft.id))
        let inbox: [Entry] = try await api.get("api/inbox")
        XCTAssertTrue(inbox.first { $0.id == "\(draft.id)-photos" }?.text.contains("Без скана") ?? false)
    }

    /// Счётчик пишется до тяжёлого шага, иначе после падения он бы не увеличился.
    func testTriesAreSavedBeforeBuild() async throws {
        let drafts = Drafts(folder: root), outbox = Outbox(folder: root)
        var draft = try capture(drafts, megabytes: 1)
        draft.processed = nil
        try drafts.save(draft)
        await drafts.finish(draft.id, outbox: outbox)   // в симуляторе сборка всегда отказывает
        let after = try XCTUnwrap(drafts.all.first)
        XCTAssertEqual(after.buildTries, 1)
        XCTAssertEqual(after.queued, true, "отказ сборки не мешает отправке")
    }

    /// Запасной способ работает сам по себе, даже если фоновый исправен.
    func testForegroundFallback() async throws {
        let before = Uploader.broken
        Uploader.broken = true
        defer { Uploader.broken = before }
        let file = root.appendingPathComponent("part.zip")
        try Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: file)
        let seen = Seen()
        try await api.upload(file, id: newID(), name: "part.zip") { seen.add($0) }
        XCTAssertGreaterThan(seen.last, 0.9)
        XCTAssertTrue(Uploader.refused(URLError(.unknown)))
        XCTAssertFalse(Uploader.refused(URLError(.notConnectedToInternet)))
        XCTAssertFalse(Uploader.refused(URLError(.networkConnectionLost)))
    }

    private struct Stats: Decodable { let hung: Int; let dropped: Int; let chunks: Int; let bytes: Int }

    private func stats() async throws -> Stats {
        let (data, _) = try await URLSession.shared.data(from: account.invite!.base.appendingPathComponent("stats"))
        return try JSONDecoder().decode(Stats.self, from: data)
    }

    /// Так и было на настоящем телефоне: сервер не отвечает на большую часть, система молча ждёт.
    /// Приложение само переходит на куски, а после обрыва продолжает с места, а не сначала.
    func testHungUploadSwitchesToChunks() async throws {
        let patience = API.patience, before = Uploader.broken
        API.patience = 4
        Uploader.broken = false
        defer {
            API.patience = patience
            Uploader.broken = before
        }
        let drafts = Drafts(folder: root), outbox = Outbox(folder: root)
        var draft = try capture(drafts, megabytes: 3)
        draft.title = "Часть зависнет"
        try drafts.save(draft)
        try FileManager.default.removeItem(at: drafts.video(draft.id))
        await drafts.finish(draft.id, outbox: outbox)
        let start = try await stats()
        await outbox.flush(account, now: true)
        let end = try await stats()
        XCTAssertEqual(outbox.problems, [])
        XCTAssertTrue(outbox.delivered.contains(draft.id))
        XCTAssertGreaterThan(end.hung, start.hung, "обычная отправка действительно зависала")
        XCTAssertGreaterThan(end.dropped, start.dropped, "обрыв посреди кусков был")
        // каждый принятый кусок записан один раз: 27 МБ фото и чуть-чуть списков
        XCTAssertLessThan(end.bytes - start.bytes, 27_200_000, "каждый байт записан один раз, после обрыва отправка не начиналась сначала")
        XCTAssertTrue(outbox.placed(draft.id))
    }

    func testConfirmFoundOnServer() async throws {
        let drafts = Drafts(folder: root), outbox = Outbox(folder: root)
        let draft = try capture(drafts, megabytes: 1)
        await drafts.finish(draft.id, outbox: outbox)
        await outbox.flush(account, now: true)
        for x in [1.0, 2.0] {
            var body = ItemBody(kind: "point", layer: "electric", name: "Розетка?", geometry: Geometry(position: [x, 0.3, 0]))
            body.parent = draft.id
            try await api.put(Draft(body: body))
        }
        await outbox.loadExtra(draft.id, account)
        var found = try XCTUnwrap(outbox.extras[draft.id])
        XCTAssertEqual(found.count, 2, "своя розетка из съёмки сюда не попадает")
        XCTAssertTrue(found.allSatisfy(\.unsure))
        let yes = await outbox.resolve(found[0], right: true, scan: draft.id, account)
        let no = await outbox.resolve(found[1], right: false, scan: draft.id, account)
        XCTAssertNil(yes)
        XCTAssertNil(no)
        found = try XCTUnwrap(outbox.extras[draft.id])
        XCTAssertEqual(found.map(\.body.name), ["Розетка"])
        XCTAssertEqual(found.first?.body.parent, draft.id)
    }
}
