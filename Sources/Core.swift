import CryptoKit
import Foundation
import Security
import simd
import UIKit

// MARK: - Данные, как их понимает сервер

struct Geometry: Codable, Equatable {
    var position: [Double]?
    var size: [Double]?
    var yaw: Double?
    var points: [[Double]]?
}

struct Mark: Codable, Identifiable, Equatable {
    var id = newID()
    var name: String
    var position: [Double]
}

struct Alignment: Codable, Equatable {
    var rms: Double
    var max: Double
    var reliable: Bool
    var count: Int
}

struct ItemBody: Codable, Equatable {
    var kind: String
    var layer: String
    var name: String
    var status = "built"
    var note = ""
    var geometry: Geometry
    var diameter: Double?
    var file: String?
    var ext: String?
    var parent: String?      // скан, вместе с которым объект двигается
    var marks: [Mark]?
    var alignment: Alignment?
    /// Откуда каждый размер: scan (лидар), guess (выдумано) и другие, как на сайте.
    var src: [String: String]?
    var color: String?
    var photos: [String]?
}

/// Предмет, который добавили к съёмке уже на сервере.
struct Extra: Decodable, Identifiable {
    let id: String
    let rev: Int
    var body: ItemBody
    /// Найден автоматически, человек ещё не подтвердил.
    var unsure: Bool { body.kind == "point" && body.name.hasSuffix("?") }

    private enum Keys: String, CodingKey { case id, rev }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        rev = try c.decode(Int.self, forKey: .rev)
        body = try ItemBody(from: decoder)
    }
}

/// Правка с постоянными id и op_id: повторная отправка не создаёт копий.
struct Draft: Codable {
    var id = newID()
    var opID = newID()
    var body: ItemBody
}

func newID() -> String { UUID().uuidString.lowercased() }

/// «k1», «K 1» и «К1» это одна метка: латинскую K меняем на русскую.
func markName(_ text: String) -> String {
    text.uppercased().filter { !$0.isWhitespace }.replacingOccurrences(of: "K", with: "К")
}

/// Экран не гаснет, пока идёт хотя бы одна съёмка или отправка.
@MainActor
enum Awake {
    private static var count = 0
    static func on() { change(1) }
    static func off() { change(-1) }
    private static func change(_ n: Int) {
        count = max(0, count + n)
        UIApplication.shared.isIdleTimerDisabled = count > 0
    }
}

extension simd_float4x4 {
    var origin: [Double] { [Double(columns.3.x), Double(columns.3.y), Double(columns.3.z)] }
    /// Поворот вокруг вертикали, как rotation.y в three.js.
    var yaw: Double { atan2(Double(-columns.0.z), Double(columns.0.x)) }
}

// MARK: - Вход по ссылке-приглашению

struct Invite {
    let base: URL
    let key: String

    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var c = URLComponents(string: text), let host = c.host, let fragment = c.fragment else { return nil }
        // по открытому http ключ можно отправлять только внутри своей сети
        let local = host == "localhost" || host.hasSuffix(".local")
        guard c.scheme == "https" || (c.scheme == "http" && local) else { return nil }
        var q = URLComponents()
        q.percentEncodedQuery = fragment
        guard let key = q.queryItems?.first(where: { $0.name == "k" })?.value, key.count >= 20 else { return nil }
        c.fragment = nil
        c.query = nil
        c.path = ""
        guard let base = c.url else { return nil }
        self.base = base
        self.key = key
    }

    init(base: URL, key: String) {
        self.base = base
        self.key = key
    }

    /// simple: только дом, без панелей редактора.
    var tasksURL: URL {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.path = "/tasks"
        c.query = "app=1"
        c.fragment = "k=\(key)"
        return c.url!
    }

    func webURL(simple: Bool, real: String? = nil) -> URL {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.path = simple ? "/" : "/edit"
        // app=2: страница во весь экран, шапки нет, «назад» рисует приложение
        if simple { c.query = "app=2" + (real.map { "&real=\($0)" } ?? "") }
        c.fragment = "k=\(key)"
        return c.url!
    }
}

enum Keychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.arratima.dacha",
        kSecAttrAccount as String: "access-key",
    ]

    static func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func write(_ value: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        var q = query
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func clear() { SecItemDelete(query as CFDictionary) }
}

@MainActor
final class Account: ObservableObject {
    @Published private(set) var invite: Invite?
    @Published private(set) var name: String

    init() {
        let d = UserDefaults.standard
        name = d.string(forKey: "name") ?? ""
        if isUITest {
            invite = Invite(base: URL(string: "http://localhost:59321")!, key: "uitest")
            return
        }
        if let text = d.string(forKey: "base"), let base = URL(string: text), let key = Keychain.read() {
            invite = Invite(base: base, key: key)
        }
    }

    /// Для проверки с тестовым сервером: ничего не сохраняет на телефоне.
    init(invite: Invite, name: String) {
        self.invite = invite
        self.name = name
    }

    func enter(link: String, name: String) async throws {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        guard !name.isEmpty else { throw AppError("Укажи имя") }
        guard let invite = Invite(link) else { throw AppError("Вставь ссылку-приглашение целиком") }
        let _: [LayerInfo] = try await API(invite: invite, author: name).get("api/layers")
        guard Keychain.write(invite.key) else { throw AppError("Не получилось сохранить доступ") }
        UserDefaults.standard.set(invite.base.absoluteString, forKey: "base")
        UserDefaults.standard.set(name, forKey: "name")
        self.name = name
        self.invite = invite
    }

    func leave() {
        Keychain.clear()
        UserDefaults.standard.removeObject(forKey: "base")
        invite = nil
    }
}

// MARK: - Сервер

struct AppError: LocalizedError {
    let text: String
    let status: Int?
    init(_ text: String, status: Int? = nil) {
        self.text = text
        self.status = status
    }
    var errorDescription: String? { text }
}

struct LayerInfo: Decodable {
    let id: String
    let name: String
}

struct AlignResult: Decodable {
    let yaw: Double
    let position: [Double]
    let rms: Double
    let max: Double
    let reliable: Bool
}

struct RemoteItem: Decodable {
    struct Place: Decodable { let position: [Double]? }
    let id: String
    let deleted: Bool
    let kind: String
    let name: String?
    let geometry: Place?
}

struct Changes: Decodable {
    let items: [RemoteItem]
    let rev: Int
    let more: Bool
}

/// Загрузка файлов идёт и тогда, когда приложение свёрнуто: ею занимается сама система.
final class Uploader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = Uploader()
    static let identifier = "com.arratima.dacha.upload"

    typealias Answer = (data: Data, status: Int)
    private let lock = NSLock()
    private var waiting: [String: CheckedContinuation<Answer, any Error>] = [:]
    private var reports: [String: @Sendable (Double) -> Void] = [:]
    private var bodies: [Int: Data] = [:]
    /// Загрузка закончилась, пока её никто не ждал: приложение запускали заново.
    private var finished: [String: Answer] = [:]
    private var wake: (() -> Void)?

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.timeoutIntervalForResource = 24 * 3600
        c.urlCache = nil
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Фоновая загрузка на этом телефоне не работает. До перезапуска приложения больше не пробуем.
    nonisolated(unsafe) static var broken = false

    /// Ошибки самой фоновой службы. Обрыв связи сюда не входит: его просто повторим позже.
    static func refused(_ error: URLError) -> Bool {
        let codes: [URLError.Code] = [.unknown, .backgroundSessionInUseByAnotherProcess, .backgroundSessionRequiresSharedContainer,
                                      .backgroundSessionWasDisconnected, .cannotOpenFile, .noPermissionsToReadFile]
        return codes.contains(error.code)
    }

    /// Загрузка зависла: снимаем её и отдаём отправку обычному способу. Ждущий получает отказ, даже если система молчит.
    func abort(_ key: String) async {
        let (session, next) = locked { (self.session, waiting.removeValue(forKey: key)) }
        for task in await session.allTasks where task.taskDescription == key { task.cancel() }
        next?.resume(throwing: URLError(.cancelled))
    }

    /// Подключается к загрузкам, начатым до перезапуска.
    func start() { _ = locked { session } }

    func events(_ done: @escaping () -> Void) {
        locked { wake = done }
        start()
    }

    /// key постоянный: если такая загрузка уже идёт, ждём её, а не начинаем вторую.
    func upload(_ request: URLRequest, file: URL, key: String, progress: @escaping @Sendable (Double) -> Void) async throws -> Answer {
        let session = locked { self.session }
        let running = await session.allTasks.contains { $0.taskDescription == key && ($0.state == .running || $0.state == .suspended) }
        if !running, !FileManager.default.fileExists(atPath: file.path), locked({ finished[key] }) == nil {
            throw AppError("Файл для отправки не найден")
        }
        return try await withCheckedThrowingContinuation { next in
            let ready: Answer? = locked {
                if let answer = finished.removeValue(forKey: key) { return answer }
                waiting.updateValue(next, forKey: key)?.resume(throwing: CancellationError())
                reports[key] = progress
                return nil
            }
            if let ready { return next.resume(returning: ready) }
            guard !running else { return }
            let task = session.uploadTask(with: request, fromFile: file)
            task.taskDescription = key
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0, let key = task.taskDescription, let report = locked({ reports[key] }) else { return }
        report(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        locked {
            let body = bodies[dataTask.taskIdentifier] ?? Data()
            if body.count < 100_000 { bodies[dataTask.taskIdentifier] = body + data }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let key = task.taskDescription else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let (next, data) = locked { () -> (CheckedContinuation<Answer, any Error>?, Data) in
            reports[key] = nil
            let data = bodies.removeValue(forKey: task.taskIdentifier) ?? Data()
            let next = waiting.removeValue(forKey: key)
            // запоминаем только ответ сервера: обрыв просто повторим
            if next == nil, error == nil, let status { finished[key] = (data, status) }
            return (next, data)
        }
        if let error { next?.resume(throwing: error) } else if let status { next?.resume(returning: (data, status)) } else {
            next?.resume(throwing: URLError(.badServerResponse))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let done = locked { () -> (() -> Void)? in
            defer { wake = nil }
            return wake
        }
        if let done { DispatchQueue.main.async(execute: done) }
    }
}

enum Checksum {
    static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try autoreleasepool(invoking: { try file.read(upToCount: 4_000_000) }), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Одна непонятная запись не должна скрывать остальные.
struct Soft<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: any Decoder) { value = try? T(from: decoder) }
}

/// Следит, что отправка идёт с нормальной скоростью. Считаем только рекорд: если система раз за разом
/// начинает файл сначала или шлёт по капле, это тоже зависание.
final class Stall: @unchecked Sendable {
    private let lock = NSLock()
    private let size: Double
    private let floor: Double
    private var best = 0.0
    private var mark = 0.0
    private var quiet = 0.0
    private var hit = false

    /// floor: сколько байт в секунду считаем минимальной скоростью.
    init(size: Int, floor: Double = 30_000) {
        self.size = Double(size)
        self.floor = floor
    }

    func moved(_ p: Double) {
        lock.lock()
        best = max(best, p)
        lock.unlock()
    }

    /// Прошло ещё столько секунд на экране. true: пора переходить на другой способ.
    func waited(_ seconds: Double, limit: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if best >= 0.999 {
            // всё передано, ждём только ответ сервера
            quiet += seconds / 3
        } else { quiet += seconds }
        if quiet >= limit {
            if best < 0.999, (best - mark) * size >= floor * limit {
                mark = best
                quiet = 0
            } else { hit = true }
        }
        return hit
    }

    var stuck: Bool { lock.lock(); defer { lock.unlock() }; return hit }
}

/// Кусками отправляем по одному файлу: на слабой связи несколько сразу только мешают друг другу.
actor Turn {
    static let shared = Turn()
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []

    func take() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { queue.append($0) }
    }

    func give() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
    }
}

struct ChunkState: Decodable {
    let done: Bool
    let have: Int
    var sha256: String?
}

struct API {
    /// Сколько секунд на экране ждём фоновую отправку без движения.
    nonisolated(unsafe) static var patience = 25.0
    let invite: Invite
    let author: String

    private static let session: URLSession = {
        // без памяти между запусками: иначе iOS месяц помнит старый совет сервера ходить по HTTP/3
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 6 * 3600
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    private struct Failure: Decodable { let error: String? }
    private struct Pair: Encodable {
        let name: String
        let from: [Double]
        let to: [Double]
    }
    private struct Pairs: Encodable { let pairs: [Pair] }
    private struct NewControl: Encodable {
        let id: String
        let op_id: String
        let item: ItemBody
    }
    private struct NewControls: Encodable { let items: [NewControl] }
    private struct Put: Encodable {
        let op_id: String
        let base_rev: Int
        let item: ItemBody
    }

    private func request(_ path: String, _ method: String, query: [URLQueryItem] = []) throws -> URLRequest {
        var c = URLComponents(url: invite.base, resolvingAgainstBaseURL: false)
        c?.path = "/" + path
        if !query.isEmpty { c?.queryItems = query }
        guard let url = c?.url else { throw AppError("Неверный адрес сервера") }
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue("Bearer \(invite.key)", forHTTPHeaderField: "Authorization")
        r.setValue(author.addingPercentEncoding(withAllowedCharacters: .alphanumerics), forHTTPHeaderField: "X-Author")
        return r
    }

    private func check(_ data: Data, _ response: URLResponse) throws {
        try check(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func check(_ data: Data, status: Int) throws {
        guard status == 200 else {
            let text = (try? JSONDecoder().decode(Failure.self, from: data))?.error
            throw AppError(text ?? "Ошибка сервера \(status)", status: status)
        }
    }

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        let (data, response) = try await Self.session.data(for: request(path, "GET", query: query))
        try check(data, response)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func send<B: Encodable>(_ path: String, _ method: String, _ body: B) async throws -> Data {
        var r = try request(path, method)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await Self.session.data(for: r)
        try check(data, response)
        return data
    }

    func put(_ draft: Draft) async throws {
        _ = try await send("api/items/\(draft.id)", "PUT", Put(op_id: draft.opID, base_rev: 0, item: draft.body))
    }

    /// Первая система координат: сервер примет её одним действием, только если опорных точек ещё нет (иначе 409).
    func initControls(_ drafts: [Draft]) async throws {
        _ = try await send("api/control-init", "POST",
                           NewControls(items: drafts.map { NewControl(id: $0.id, op_id: $0.opID, item: $0.body) }))
    }

    private struct NewNote: Encodable {
        let id: String
        let text: String
        let files: [String]
    }

    /// Размеры текстом в «Прислать». Повтор с тем же id копию не создаёт.
    func note(_ note: NoteJob) async throws {
        _ = try await send("api/inbox", "POST", NewNote(id: note.id, text: note.text, files: note.parts?.map(\.fileID) ?? []))
    }

    struct Reply: Decodable {
        let id: String
        let status: String
        let answer: String
    }

    func replies() async throws -> [Reply] { try await get("api/inbox") }

    /// Что добавили к съёмке после отправки: розетки, найденные на ПК, и правки людей.
    func extra(_ id: String) async throws -> [Extra] {
        let list: [Soft<Extra>] = try await get("api/scan/\(id)/extra")
        return list.compactMap(\.value)
    }

    /// nil удаляет предмет. Если его уже изменил кто-то другой, сервер откажет.
    func resolve(_ item: Extra, _ body: ItemBody?) async throws {
        struct Change: Encodable {
            let op_id = newID()
            let base_rev: Int
            let item: ItemBody?
        }
        _ = try await send("api/items/\(item.id)", body == nil ? "DELETE" : "PUT", Change(base_rev: item.rev, item: body))
    }

    func file(_ id: String) async throws -> Data {
        let (data, response) = try await Self.session.data(for: request("files/\(id)", "GET"))
        try check(data, response)
        return data
    }

    /// Съёмки, для которых на ПК собрана реалистичная комната.
    func reals() async throws -> [String] { try await get("api/reals") }
    func rooms() async throws -> [String] { try await get("api/scan-rooms") }
    func scans() async throws -> [String] { try await get("api/scans") }
    func names() async throws -> [String: String] { try await get("api/scan-names") }
    func openTasks() async throws -> Int { (try await get("api/tasks/count") as [String: Int])["open"] ?? 0 }

    func preview() async throws -> Data {
        let (data, response) = try await Self.session.data(for: request("api/preview", "GET"))
        try check(data, response)
        return data
    }

    /// Новое название съёмки видно и на сайте.
    func rename(_ id: String, _ name: String) async throws {
        struct Name: Encodable { let name: String }
        _ = try await send("api/scan/\(id)/name", "POST", Name(name: name))
    }

    private struct Uploaded: Decodable { let sha256: String }

    /// Сервер сверяет контрольную сумму. Если файл с таким id уже есть, сверяем её сами.
    func upload(_ file: URL, id: String, name: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let sum = try await Task.detached(priority: .utility) { try Checksum.sha256(file) }.value
        let r = try request("api/files", "POST", query: [
            URLQueryItem(name: "id", value: id), URLQueryItem(name: "name", value: name), URLQueryItem(name: "sha256", value: sum),
        ])
        // часть уже начали отправлять кусками или фоновая отправка не работает: продолжаем кусками
        let begun: ChunkState? = try? await get("api/chunk", query: [URLQueryItem(name: "id", value: id), URLQueryItem(name: "sha256", value: sum)])
        let key = "\(invite.base.host ?? "")|\(id)"
        let visible = await Self.onScreen
        // приложение открыто: куски надёжнее фоновой службы. Фоновую берём, только если приложение свернули
        if let begun, begun.done || visible {
            if !begun.done { await Uploader.shared.abort(key) }
            do { return try await chunks(file, id: id, name: name, sum: sum, progress: progress) } catch is Hidden {}
        }
        let answer: Uploader.Answer
        let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let stall = Stall(size: bytes), patience = Self.patience
        let watch = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                // в фоне не торопим: там отправкой управляет система
                if await Self.onScreen, stall.waited(1, limit: patience) { return await Uploader.shared.abort(key) }
            }
        }
        defer { watch.cancel() }
        do {
            guard !Uploader.broken else { throw URLError(.unknown) }
            answer = try await Uploader.shared.upload(r, file: file, key: key) { p in
                stall.moved(p)
                progress(p)
            }
        } catch let error as URLError {
            // сервер только что отвечал, а фоновая служба отказала: верим серверу, а не ей
            let back = await Self.onScreen
            guard Uploader.refused(error) || stall.stuck || error.code == .cancelled || (back && begun != nil) else { throw error }
            // система отказала, отменила отправку (приложение закрывали) или зависла: отправляем кусками, пока приложение открыто
            watch.cancel()
            if Uploader.refused(error) { Uploader.broken = true }
            do { return try await chunks(file, id: id, name: name, sum: sum, progress: progress) } catch is Hidden { throw error }
        }
        try check(answer.data, status: answer.status)
        guard try JSONDecoder().decode(Uploaded.self, from: answer.data).sha256 == sum else {
            throw AppError("На сервере другой файл с таким же номером")
        }
    }

    /// Приложение свернули: остаток файла отдаём фоновой службе.
    private struct Hidden: Error {}
    @MainActor private static var onScreen: Bool { UIApplication.shared.applicationState == .active }

    /// Отправка кусками, размер подбираем по скорости. После обрыва или перезапуска продолжаем с того места, докуда сервер уже записал.
    func chunks(_ file: URL, id: String, name: String, sum: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 else { throw AppError("Файл для отправки пустой") }
        let base = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "sha256", value: sum)]
        await Turn.shared.take()
        defer { Task { await Turn.shared.give() } }
        var state: ChunkState = try await get("api/chunk", query: base)
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var fails = 0, step = 256_000
        while !state.done {
            try Task.checkCancellation()
            guard await Self.onScreen else { throw Hidden() }
            progress(Double(state.have) / Double(size))
            do {
                try reader.seek(toOffset: UInt64(min(state.have, size)))
                let data = try reader.read(upToCount: step) ?? Data()
                let r = try request("api/chunk", "POST", query: base + [
                    URLQueryItem(name: "name", value: name), URLQueryItem(name: "size", value: String(size)),
                    URLQueryItem(name: "offset", value: String(state.have)),
                ])
                let began = Date()
                let (body, response) = try await Self.session.upload(for: r, from: data)
                try check(body, response)
                // быстро: берём больше, медленно: меньше, чтобы обрыв стоил дёшево
                let took = Date().timeIntervalSince(began)
                if took < 3 { step = min(2_000_000, step * 2) } else if took > 15 { step = max(32_000, step / 2) }
                let next = try JSONDecoder().decode(ChunkState.self, from: body)
                if !next.done, next.have <= state.have { throw AppError("Сервер не принял часть файла", status: 503) }
                state = next
                fails = 0
            } catch {
                // короткий обрыв или занятый сервер: ждём и узнаём у сервера, что уже записано
                let retry = error is URLError || (error as? AppError)?.status == 503 || (error as? AppError)?.status == 502
                fails += 1
                step = max(32_000, step / 4)
                guard retry, fails < 8 else { throw error }
                try await Task.sleep(for: .seconds(min(8, fails * 2)))
                if let now: ChunkState = try? await get("api/chunk", query: base) { state = now }
            }
        }
        guard state.sha256 == sum else { throw AppError("На сервере другой файл с таким же номером") }
        progress(1)
    }

    /// Опорные точки, которые уже есть в модели.
    func controls() async throws -> [String: [Double]] {
        var live: [String: RemoteItem] = [:]
        var since = 0
        while true {
            let page: Changes = try await get("api/changes", query: [URLQueryItem(name: "since", value: String(since))])
            for item in page.items where item.kind == "control" { live[item.id] = item.deleted ? nil : item }
            since = page.rev
            if !page.more { break }
        }
        var out: [String: [Double]] = [:]
        var twice = Set<String>()
        for item in live.values {
            guard let name = item.name.map(markName), let p = item.geometry?.position, p.count == 3 else { continue }
            if out.updateValue(p, forKey: name) != nil { twice.insert(name) }
        }
        // если точек с одним именем две, непонятно, какая верная: обе не используем
        for name in twice { out[name] = nil }
        return out
    }

    func align(_ marks: [Mark], to controls: [String: [Double]]) async throws -> AlignResult {
        let pairs = marks.compactMap { m in controls[markName(m.name)].map { Pair(name: m.name, from: m.position, to: $0) } }
        return try JSONDecoder().decode(AlignResult.self, from: try await send("api/align", "POST", Pairs(pairs: pairs)))
    }
}

// MARK: - Очередь отправки

/// Готовый скан со всем содержимым. Лежит на диске, пока сервер не примет его целиком.
struct Job: Codable, Identifiable {
    var id = newID()
    var title: String
    var fileName: String
    var created = Date()
    var fileID = newID()
    var scan: Draft
    var children: [Draft]
    var fileSent = false
    /// Решение о месте скана принимаем один раз и храним: после обрыва оно не должно измениться.
    var placed = false
    var newControls: [Draft] = []
    /// Человек сам выбрал «Первый скан модели».
    var isBase = false
    var server: String?
}

struct NoteJob: Codable, Identifiable {
    /// Архив packs/<file>. fileID постоянный: повторная загрузка не создаёт копию.
    struct Part: Codable {
        var fileID: String
        var file: String
        var sent = false
    }

    var id: String
    var title: String
    var text: String
    var parts: [Part]?
    var server: String?
    // так хранила один архив версия 0.4.0
    var pack: Bool?
    var fileID: String?
    var fileSent: Bool?
}

@MainActor
final class Outbox: ObservableObject {
    @Published private(set) var notes: [NoteJob] = []
    @Published private(set) var noteErrors: [String: String] = [:]
    /// Съёмки, все фото которых сервер получил и сверил.
    @Published private(set) var delivered = Set(UserDefaults.standard.stringArray(forKey: "delivered") ?? [])
    @Published private(set) var jobs: [Job] = []
    @Published private var placedIDs = Set(UserDefaults.standard.stringArray(forKey: "placed") ?? [])
    @Published private(set) var sending: String?
    @Published private(set) var progress = 0.0
    /// Ответы по съёмкам: номер съёмки → что сделано.
    @Published private(set) var answers: [String: String] = [:]
    @Published private(set) var reals = Set<String>()
    /// Съёмки, у которых на сайте уже построены стены.
    @Published private(set) var rooms = Set(UserDefaults.standard.stringArray(forKey: "rooms") ?? [])
    /// Названия с сайта: там съёмку могли переименовать.
    @Published private(set) var names = UserDefaults.standard.dictionary(forKey: "names") as? [String: String] ?? [:]
    /// Сколько заданий ждут ответа.
    @Published private(set) var tasks = isUITest ? 2 : UserDefaults.standard.integer(forKey: "tasks")
    /// Вид дома для главного экрана, хранится и без связи.
    @Published private(set) var house = isUITest ? nil : UIImage(contentsOfFile: Outbox.houseFile.path)
    private static var houseFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("house.jpg")
    }
    @Published private(set) var extras: [String: [Extra]] = [:]
    @Published private(set) var errors: [String: String] = [:]
    private var busy = false
    /// После ошибки пробуем всё реже, чтобы не тратить трафик впустую.
    private var later: [String: (tries: Int, at: Date)] = [:]
    private let root: URL

    /// folder: своя папка для проверок.
    init(folder: URL? = nil) {
        let base = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = base.appendingPathComponent("outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        jobs = dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("job.json")) else { return nil }
            return try? JSONDecoder().decode(Job.self, from: data)
        }.sorted { $0.created < $1.created }
        if let data = try? Data(contentsOf: notesFile), let saved = try? JSONDecoder().decode([NoteJob].self, from: data) {
            notes = saved.map { old in
                var note = old
                if note.pack == true, note.parts == nil, let fileID = note.fileID {
                    note.parts = [NoteJob.Part(fileID: fileID, file: "\(note.id).zip", sent: note.fileSent == true)]
                }
                return note
            }
        }
    }

    private var notesFile: URL { root.deletingLastPathComponent().appendingPathComponent("notes.json") }

    private func storeNotes(_ list: [NoteJob]) throws {
        try JSONEncoder().encode(list).write(to: notesFile, options: .atomic)
        notes = list
    }

    private func packFile(_ name: String) -> URL {
        root.deletingLastPathComponent().appendingPathComponent("packs", isDirectory: true).appendingPathComponent(name)
    }

    /// Пока запись не сохранена, архивы остаются и их можно собрать заново.
    func addNote(id: String, title: String, text: String, packs: [URL] = []) throws {
        guard !notes.contains(where: { $0.id == id }) else { return }
        guard !packs.isEmpty else { return try storeNotes(notes + [NoteJob(id: id, title: title, text: text)]) }
        try FileManager.default.createDirectory(at: packFile("x").deletingLastPathComponent(), withIntermediateDirectories: true)
        let parts = try packs.enumerated().map { n, pack -> NoteJob.Part in
            let part = NoteJob.Part(fileID: "\(id)-\(n)", file: "\(id)-\(n).zip")
            try? FileManager.default.removeItem(at: packFile(part.file))
            try FileManager.default.moveItem(at: pack, to: packFile(part.file))
            return part
        }
        try storeNotes(notes + [NoteJob(id: id, title: title, text: text, parts: parts)])
    }

    private func wait(_ id: String) -> Bool { later[id].map { $0.at > Date() } ?? false }

    private func postpone(_ id: String) {
        let tries = (later[id]?.tries ?? 0) + 1
        later[id] = (tries, Date().addingTimeInterval([60, 300, 1800][min(tries, 3) - 1]))
    }

    /// Нет связи или доступ закрыт: остальное сейчас тоже не уйдёт.
    private func offline(_ error: any Error) -> Bool {
        guard let e = error as? URLError else { return false }
        return !Uploader.refused(e)
    }
    private func stops(_ error: any Error) -> Bool { offline(error) || (error as? AppError)?.status == 401 }
    private func text(_ error: any Error) -> String { offline(error) ? "Нет связи, отправится позже" : explain(error) }

    private func send(_ first: NoteJob, _ api: API) async throws {
        var note = first
        let server = api.invite.base.absoluteString
        if let started = note.server, started != server {
            throw AppError("Съёмку начали отправлять на другой сервер (\(URL(string: started)?.host ?? started)). Войди туда, и отправка продолжится")
        }
        func store() throws {
            let now = note
            try storeNotes(notes.map { $0.id == now.id ? now : $0 })
        }
        if note.server == nil {
            note.server = server
            try store()
        }
        let parts = note.parts ?? [], total = Double(max(1, parts.count)), title = note.title, id = note.id
        // все части отдаём системе сразу: тогда они уйдут и со свёрнутым приложением
        progress = shares.values.reduce(0, +) / total
        try await withThrowingTaskGroup(of: Int.self) { group in
            for (n, part) in parts.enumerated() where !part.sent {
                let file = packFile(part.file)
                group.addTask {
                    try await api.upload(file, id: part.fileID, name: "\(title) \(n + 1).zip") { [weak self] p in
                        Task { @MainActor in self?.report(id, n, p, of: total) }
                    }
                    return n
                }
            }
            var problem: (any Error)?
            while let result = await group.nextResult() {
                switch result {
                case .success(let n):
                    note.parts?[n].sent = true
                    try store()
                case .failure(let error): problem = problem ?? error
                }
            }
            if let problem { throw problem }
        }
        try await api.note(note)
        if note.parts != nil, id.hasSuffix("-photos") {
            delivered.insert(String(id.dropLast(7)))
            UserDefaults.standard.set(Array(delivered), forKey: "delivered")
        } else if id.hasSuffix("-video") {
            delivered.insert(id)
            UserDefaults.standard.set(Array(delivered), forKey: "delivered")
        }
        try storeNotes(notes.filter { $0.id != id })
        for part in parts { try? FileManager.default.removeItem(at: packFile(part.file)) }
    }

    private var shares: [Int: Double] = [:]
    private func report(_ id: String, _ n: Int, _ p: Double, of total: Double) {
        guard sending == id else { return }
        shares[n] = max(shares[n] ?? 0, p)
        progress = min(1, max(progress, (shares.values.reduce(0, +)) / total))
    }

    /// false: остановиться, связи нет или доступ закрыт.
    private func sendNotes(packs: Bool, _ api: API) async -> Bool {
        for note in notes where (note.parts != nil) == packs && !wait(note.id) {
            sending = note.id
            progress = 0
            shares = Dictionary(uniqueKeysWithValues: (note.parts ?? []).enumerated().map { ($0.offset, $0.element.sent ? 1 : 0) })
            noteErrors[note.id] = nil
            do {
                try await send(note, api)
                later[note.id] = nil
            } catch {
                noteErrors[note.id] = text(error)
                if stops(error) { return false }
                postpone(note.id)
            }
        }
        return true
    }

    private func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    private func store(_ job: Job) throws {
        try JSONEncoder().encode(job).write(to: folder(job.id).appendingPathComponent("job.json"), options: .atomic)
        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i] = job }
    }

    func add(id: String, title: String, file: URL, layer: String, marks: [Mark], children: [ItemBody]) throws {
        guard !jobs.contains(where: { $0.id == id }) else { return }
        let ext = file.pathExtension.lowercased()
        let scanID = id   // по нему архив фото связан со сканом
        // номера зависят только от съёмки: повтор после сбоя не создаёт копий
        let fileID = "\(id)-file"
        let scan = ItemBody(kind: "scan", layer: layer, name: title, geometry: Geometry(position: [0, 0, 0], yaw: 0),
                            file: fileID, ext: ext, marks: marks)
        let drafts = children.enumerated().map { n, child -> Draft in
            var body = child
            body.parent = scanID
            return Draft(id: "\(id)-c\(n)", opID: "\(id)-o\(n)", body: body)
        }
        let job = Job(id: id, title: title, fileName: "scan.\(ext)", fileID: fileID,
                      scan: Draft(id: scanID, opID: "\(id)-scan", body: scan), children: drafts)
        try FileManager.default.createDirectory(at: folder(job.id), withIntermediateDirectories: true)
        do {
            try FileManager.default.moveItem(at: file, to: folder(job.id).appendingPathComponent(job.fileName))
            try store(job)
        } catch {
            // скан не теряем: возвращаем файл на место, чтобы сохранить ещё раз
            try? FileManager.default.moveItem(at: folder(job.id).appendingPathComponent(job.fileName), to: file)
            try? FileManager.default.removeItem(at: folder(job.id))
            throw error
        }
        jobs.append(job)
    }

    func refresh(_ account: Account) async {
        guard !isUITest, let invite = account.invite else { return }
        let api = API(invite: invite, author: account.name)
        if let ready = try? await api.reals(), Set(ready) != reals { reals = Set(ready) }
        if let ready = try? await api.rooms(), Set(ready) != rooms {
            rooms = Set(ready)
            UserDefaults.standard.set(ready, forKey: "rooms")
        }
        if let open = try? await api.openTasks(), open != tasks {
            tasks = open
            UserDefaults.standard.set(open, forKey: "tasks")
        }
        if let list = try? await api.names(), list != names {
            names = list
            UserDefaults.standard.set(list, forKey: "names")
        }
        if let data = try? await api.preview(), data != (try? Data(contentsOf: Self.houseFile)), let image = UIImage(data: data) {
            try? data.write(to: Self.houseFile, options: .atomic)
            house = image
        }
        // съёмки, отправленные прошлыми версиями
        if let scans = try? await api.scans(), !Set(scans).isSubset(of: placedIDs) {
            placedIDs.formUnion(scans)
            UserDefaults.standard.set(Array(placedIDs), forKey: "placed")
        }
        guard let list = try? await api.replies() else { return }
        // у съёмки две записи, размеры и фото: «Готово» только когда обработаны обе
        func base(_ id: String) -> String { id.hasSuffix("-photos") ? String(id.dropLast(7)) : id }
        var out: [String: String] = [:]
        for (id, replies) in Dictionary(grouping: list.filter { !$0.id.hasSuffix("-video") }, by: { base($0.id) }) where replies.allSatisfy({ $0.status == "done" }) {
            let main = replies.first { $0.id.hasSuffix("-photos") } ?? replies[0]
            out[id] = main.answer.isEmpty ? replies.map(\.answer).first { !$0.isEmpty } ?? "" : main.answer
        }
        if out != answers { answers = out }
    }

    func rename(_ id: String, _ name: String, _ account: Account) async {
        guard !isUITest, placed(id), let invite = account.invite else { return }
        do { try await API(invite: invite, author: account.name).rename(id, name) } catch { errors[id] = "Название на сайте не поменялось: \(text(error))" }
    }

    func loadExtra(_ id: String, _ account: Account) async {
        if isUITest, extras[id] == nil { extras[id] = Demo.found }
        guard !isUITest, let invite = account.invite,
              let list = try? await API(invite: invite, author: account.name).extra(id) else { return }
        extras[id] = list
    }

    /// Верно: убираем знак вопроса. Неверно: удаляем находку. Возвращает текст ошибки.
    func resolve(_ item: Extra, right: Bool, scan: String, _ account: Account) async -> String? {
        guard let invite = account.invite else { return "Нет доступа" }
        var body = item.body
        body.name = String(body.name.dropLast())
        body.note = "Найдено автоматически, подтвердил человек."
        if isUITest {
            extras[scan] = right ? extras[scan]?.map { e in
                var e = e
                if e.id == item.id { e.body = body }
                return e
            } : extras[scan]?.filter { $0.id != item.id }
            return nil
        }
        do {
            try await API(invite: invite, author: account.name).resolve(item, right ? body : nil)
        } catch let e as AppError where e.status == 409 {
            await loadExtra(scan, account)
            return "Этот предмет уже изменили"
        } catch { return text(error) }
        await loadExtra(scan, account)
        return nil
    }


    /// Скан со стенами уже на сервере: комнату можно открыть с сайта.
    func placed(_ id: String) -> Bool { !jobs.contains { $0.id == id } && placedIDs.contains(id) }

    /// Что происходит с отправкой съёмки. nil: в очереди ничего нет.
    func state(_ id: String) -> String? {
        let waiting = jobs.contains { $0.id == id } || notes.contains { $0.id == id || $0.id == "\(id)-photos" || $0.id == "\(id)-video" }
        guard waiting else { return nil }
        if sending == "\(id)-video" { return "Отправляется видео \(Int(progress * 100))%" }
        if sending == id || sending == "\(id)-photos" { return "Отправляется \(Int(progress * 100))%" }
        return problem(id) ?? "Ждёт отправки"
    }

    func problem(_ id: String) -> String? { errors[id] ?? noteErrors[id] ?? noteErrors["\(id)-photos"] ?? noteErrors["\(id)-video"] }
    var problems: [String] { Array(errors.values) + Array(noteErrors.values) }

    func remove(_ job: Job) {
        guard sending != job.id else { return }
        try? FileManager.default.removeItem(at: folder(job.id))
        jobs.removeAll { $0.id == job.id }
        errors[job.id] = nil
    }

    /// now: человек нажал «Повторить», паузы после ошибок не ждём.
    func flush(_ account: Account, now: Bool = false) async {
        if now { later = [:] }
        guard !busy, !isUITest, let invite = account.invite else { return }
        guard !jobs.isEmpty || !notes.isEmpty else { return }
        busy = true
        defer {
            busy = false
            sending = nil
        }
        let api = API(invite: invite, author: account.name)
        // сначала размеры и сканы, тяжёлые архивы фото в конце
        guard await sendNotes(packs: false, api) else { return }
        var tried = Set<String>()
        while let job = jobs.first(where: { !tried.contains($0.id) && !wait($0.id) }) {
            tried.insert(job.id)
            sending = job.id
            progress = 0
            errors[job.id] = nil
            do {
                try await deliver(job, api)
                placedIDs.insert(job.id)
                UserDefaults.standard.set(Array(placedIDs), forKey: "placed")
                try? FileManager.default.removeItem(at: folder(job.id))
                jobs.removeAll { $0.id == job.id }
                later[job.id] = nil
            } catch {
                errors[job.id] = text(error)
                if stops(error) { return }
                postpone(job.id)
            }
        }
        _ = await sendNotes(packs: true, api)
    }

    private func deliver(_ original: Job, _ api: API) async throws {
        var job = original
        let server = api.invite.base.absoluteString
        if let started = job.server, started != server { throw AppError("Этот скан начали отправлять на другой сервер") }
        if job.server == nil {
            job.server = server
            try store(job)
        }
        if !job.fileSent {
            let file = folder(job.id).appendingPathComponent(job.fileName)
            try await api.upload(file, id: job.fileID, name: "\(job.title).\(file.pathExtension)") { [weak self] p in
                Task { @MainActor in self?.progress = p }
            }
            job.fileSent = true
            try store(job)
        }
        if !job.placed {
            try await place(&job, api)
            job.placed = true
            try store(job)
        }
        for draft in job.newControls {
            do { try await api.put(draft) } catch let e as AppError where e.status == 409 {
                continue   // такую точку уже поставил другой телефон
            }
        }
        try await api.put(job.scan)
        for draft in job.children { try await api.put(draft) }
    }

    private func place(_ job: inout Job, _ api: API) async throws {
        let marks = job.scan.body.marks ?? []
        if job.isBase, marks.count >= 3 {
            if job.newControls.isEmpty {
                job.newControls = marks.map { Self.control($0.name, $0.position) }
                try store(job)   // после обрыва повторим тот же запрос с теми же id
            }
            do {
                try await api.initControls(job.newControls)
                job.newControls = []
                return
            } catch let e as AppError where e.status == 409 {
                // систему уже задал другой скан: совмещаем с ней
                job.newControls = []
                job.isBase = false
                try store(job)
            }
        }
        let known = try await api.controls()
        let common = marks.filter { known[markName($0.name)] != nil }
        guard common.count >= 2 else {
            job.scan.body.name += " (не совмещён)"
            return
        }
        do {
            let r = try await api.align(common, to: known)
            guard r.max <= 0.05 else {
                job.scan.body.name += " (не совмещён, ошибка \(Int((r.max * 100).rounded())) см)"
                return
            }
            job.scan.body.geometry = Geometry(position: r.position, yaw: r.yaw)
            job.scan.body.src = ["place": "scan"]
            job.scan.body.alignment = Alignment(rms: r.rms, max: r.max, reliable: r.reliable, count: common.count)
            guard r.reliable else { return }
            // новые метки становятся опорными, чтобы следующие сканы могли продолжить цепочку
            let c = cos(r.yaw), s = sin(r.yaw)
            job.newControls = marks.filter { known[markName($0.name)] == nil }.map { m in
                let p = m.position
                return Self.control(m.name, [c * p[0] + s * p[2] + r.position[0], p[1] + r.position[1],
                                             -s * p[0] + c * p[2] + r.position[2]])
            }
        } catch let e as AppError where e.status == 400 {
            job.scan.body.name += " (не совмещён)"   // точки слишком близко
        }
    }

    private static func control(_ name: String, _ position: [Double]) -> Draft {
        Draft(body: ItemBody(kind: "control", layer: "control", name: markName(name), geometry: Geometry(position: position),
                             src: ["place": "scan"]))
    }
}
