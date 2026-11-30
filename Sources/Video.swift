import ARKit
import AVFoundation
import SwiftUI

/// Видео пишется кусками каждые 2 секунды: если приложение закроется, уже снятое останется и откроется.
/// Все методы вызываются по очереди на queue.
final class VideoFile: @unchecked Sendable {
    let queue = DispatchQueue(label: "dacha.video", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let poses: FileHandle
    private(set) var firstTime: TimeInterval?
    private var lastTime: TimeInterval = 0

    init(dir: URL, width: Int, height: Int) throws {
        writer = try AVAssetWriter(outputURL: dir.appendingPathComponent(VideoPack.video), fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        func settings(_ codec: AVVideoCodecType) -> [String: Any] {
            [AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
             AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 7_000_000, AVVideoMaxKeyFrameIntervalKey: 60]]
        }
        let hevc = settings(.hevc)
        input = AVAssetWriterInput(mediaType: .video,
                                   outputSettings: writer.canApply(outputSettings: hevc, forMediaType: .video) ? hevc : settings(.h264))
        input.expectsMediaDataInRealTime = true
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)   // телефон держат вертикально
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw AppError("видео этого размера не записать") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? AppError("запись не началась") }
        let list = dir.appendingPathComponent(VideoPack.poses)
        try Data().write(to: list)
        poses = try FileHandle(forWritingTo: list)
    }

    /// pose: строка с положением камеры для этого кадра. false: запись остановилась.
    func append(_ image: CVPixelBuffer, time: TimeInterval, pose: Data?) -> Bool {
        guard writer.status == .writing else { return false }
        guard firstTime == nil || time > lastTime, input.isReadyForMoreMediaData else { return true }
        let at = CMTime(seconds: time, preferredTimescale: 90_000)
        if firstTime == nil {
            writer.startSession(atSourceTime: at)
            firstTime = time
        }
        guard adaptor.append(image, withPresentationTime: at) else { return false }
        lastTime = time
        if let pose { try? poses.write(contentsOf: pose) }
        return true
    }

    func finish() async {
        let ready: Bool = await withCheckedContinuation { done in
            queue.async { [self] in
                try? poses.close()
                let ready = writer.status == .writing && firstTime != nil
                if ready { input.markAsFinished() }
                done.resume(returning: ready)
            }
        }
        if ready { await writer.finishWriting() }
    }
}

/// Полное видео съёмки: те же кадры, по которым работает лидар, плюс голос.
/// Видео дополняет съёмку. Любая ошибка здесь не мешает фото и скану.
@MainActor
final class VideoRecorder: NSObject, ObservableObject {
    @Published private(set) var seconds = 0
    @Published private(set) var recording = false
    @Published private(set) var sound = false
    /// Почему видео или звук не пишутся. Показываем сразу, а не после съёмки.
    @Published private(set) var problem = ""
    private let dir: URL
    private weak var session: ARSession?
    private var link: CADisplayLink?
    private var file: VideoFile?
    private var audio: AVAudioRecorder?
    private var audioStart: TimeInterval?
    private var firstTime: TimeInterval?
    private var lastTime: TimeInterval = 0
    private var busy = false
    private var ticks = 0
    private var closing: Task<Void, Never>?

    init(dir: URL) { self.dir = dir }

    static func askMicrophone() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }

    func start(_ session: ARSession) {
        guard link == nil, closing == nil else { return }
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return fail("Видео не пишется: \(error.localizedDescription)") }
        self.session = session
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func startAudio() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            problem = "Нет доступа к микрофону, голос не пишется"
            return
        }
        do {
            let system = AVAudioSession.sharedInstance()
            try system.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
            try? system.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try system.setActive(true)
            // caf читается и тогда, когда запись оборвалась
            let audio = try AVAudioRecorder(url: dir.appendingPathComponent(VideoPack.audio), settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
            ])
            guard audio.record() else { throw AppError("запись не началась") }
            audioStart = CACurrentMediaTime()   // те же часы, что у кадров ARKit
            self.audio = audio
            sound = true
        } catch {
            sound = false
            problem = "Голос не пишется: \(error.localizedDescription)"
        }
    }

    private func fail(_ text: String) {
        problem = text
        stop()
    }

    private func saveInfo() {
        var info: [String: Double] = [:]
        info["video"] = firstTime
        info["audio"] = audioStart
        try? JSONEncoder().encode(info).write(to: dir.appendingPathComponent(VideoPack.info), options: .atomic)
    }

    @objc private func tick() {
        guard !busy, let frame = session?.currentFrame, frame.timestamp > lastTime else { return }
        ticks += 1
        // телефон перегрелся: пишем реже, чтобы лидару хватало сил
        let hot = ProcessInfo.processInfo.thermalState
        if hot == .critical { return fail("Телефон перегрелся, видео остановилось. Нажми «Готово», остуди его и сними остальное новой частью") }
        if hot == .serious, ticks % 2 == 0 { return }
        if ticks % 150 == 1, let free = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < 2_500_000_000 { return fail("Кончается место, видео остановилось. Нажми «Готово» и освободи место") }
        let image = frame.capturedImage, time = frame.timestamp
        if file == nil {
            do {
                file = try VideoFile(dir: dir, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
            } catch { return fail("Видео не пишется: \(error.localizedDescription)") }
            firstTime = time
            recording = true
            startAudio()
            saveInfo()
        }
        guard let file else { return }
        lastTime = time
        let now = Int(time - (firstTime ?? time))
        if now != seconds { seconds = now }
        // звонок или другая программа могли остановить запись голоса
        if let audio, !audio.isRecording, sound {
            sound = audio.record()
            if !sound { problem = "Голос перестал писаться. Нажми «Готово» и сними остальное новой частью" }
        }
        let pose = VideoPack.line(frame)
        busy = true
        let box = Frame(image: image)
        file.queue.async { [weak self] in
            let ok = file.append(box.image, time: time, pose: pose)
            Task { @MainActor in
                self?.busy = false
                if !ok { self?.fail("Видео остановилось. Нажми «Готово» и сними остальное новой частью") }
            }
        }
    }

    /// Буфер кадра только читаем, поэтому его можно передать в другую очередь.
    private struct Frame: @unchecked Sendable { let image: CVPixelBuffer }

    func stop() {
        link?.invalidate()
        link = nil
        session = nil
        guard closing == nil else { return }
        recording = false
        audio?.stop()
        if audio != nil { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        audio = nil
        let file = file
        self.file = nil
        closing = Task { await file?.finish() }
    }

    /// Ждёт, пока видео допишется. Съёмку задерживает не больше чем на 15 секунд.
    func finish() async {
        stop()
        guard let closing else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Once(done)
            Task { await closing.value; once.resume() }
            Task { try? await Task.sleep(for: .seconds(15)); once.resume() }
        }
    }

    @MainActor
    private final class Once {
        private var done: CheckedContinuation<Void, Never>?
        init(_ done: CheckedContinuation<Void, Never>) { self.done = done }
        func resume() {
            done?.resume()
            done = nil
        }
    }
}

enum VideoPack {
    static let video = "video.mov", audio = "audio.caf", poses = "poses.jsonl", info = "info.json"

    private struct Pose: Encodable { let t: Double, k: [Float], m: [Float] }

    /// Положение камеры для кадра: по нему любой кадр видео можно привязать к комнате.
    static func line(_ frame: ARFrame) -> Data? {
        let k = frame.camera.intrinsics, t = frame.camera.transform
        let m = (0..<3).flatMap { row in (0..<4).map { t[$0][row] } }
        guard m.allSatisfy(\.isFinite) else { return nil }
        var data = try? JSONEncoder().encode(Pose(t: frame.timestamp, k: [k[0][0], k[1][1], k[2][0], k[2][1]], m: m))
        data?.append(0x0A)
        return data
    }

    static func exists(_ dir: URL) -> Bool {
        let size = try? dir.appendingPathComponent(video).resourceValues(forKeys: [.fileSizeKey]).fileSize
        return (size ?? 0) > 0
    }

    /// Видео длинное, поэтому режем файлы на куски. На ПК они склеиваются по имени: video.mov.000, video.mov.001…
    /// Каждый кусок уходит отдельным архивом: после обрыва повторяется только он.
    static func split(_ dir: URL, to out: URL, limit: Int = 10_000_000) throws -> [URL] {
        let fm = FileManager.default
        try? fm.removeItem(at: out)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        var packs: [URL] = []
        // сервер принимает до 200 частей: длинное видео режем крупнее
        let size = (try? dir.appendingPathComponent(video).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let limit = max(limit, min(25_000_000, size / 150 + 1))
        for name in [info, poses, audio, video] {
            guard let file = try? FileHandle(forReadingFrom: dir.appendingPathComponent(name)) else { continue }
            defer { try? file.close() }
            var n = 0
            while let data = try autoreleasepool(invoking: { try file.read(upToCount: limit) }), !data.isEmpty {
                let folder = out.appendingPathComponent("part", isDirectory: true)
                try? fm.removeItem(at: folder)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: folder.appendingPathComponent(String(format: "%@.%03d", name, n)))
                let pack = out.appendingPathComponent("\(packs.count).zip")
                try PhotoPack.zip(folder, to: pack)
                try? fm.removeItem(at: folder)
                packs.append(pack)
                n += 1
            }
        }
        return packs
    }
}

/// Красная точка и время: видно, что видео пишется и есть ли звук.
struct VideoBadge: View {
    @ObservedObject var video: VideoRecorder

    var body: some View {
        if video.recording {
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 10, height: 10)
                Text(String(format: "%d:%02d", video.seconds / 60, video.seconds % 60)).monospacedDigit()
                Image(systemName: video.sound ? "mic.fill" : "mic.slash.fill").foregroundStyle(video.sound ? .white : .yellow)
            }
            .font(.subheadline.bold()).foregroundStyle(.white)
            .padding(.horizontal, 12).frame(height: 34).background(.black.opacity(0.62), in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(video.sound ? "Видео пишется со звуком" : "Видео пишется без звука")
        }
    }
}

struct VideoProblem: View {
    @ObservedObject var video: VideoRecorder

    var body: some View {
        if !video.problem.isEmpty {
            Label(video.problem, systemImage: "exclamationmark.triangle.fill").font(.headline).foregroundStyle(.white)
                .padding(12).background(.red, in: RoundedRectangle(cornerRadius: 14))
        }
    }
}

/// Фонарик во время съёмки. ARKit держит камеру сам, но вспышкой управлять можно.
@MainActor
final class Torch: ObservableObject {
    @Published private(set) var on = false
    let available = AVCaptureDevice.default(for: .video)?.hasTorch ?? false

    func toggle() { set(!on) }

    func set(_ value: Bool) {
        guard value != on || !value, let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            // половина яркости: полная быстро греет телефон, и съёмка остановится
            if value { try device.setTorchModeOn(level: 0.5) } else { device.torchMode = .off }
            on = value
        } catch { on = false }
    }
}
