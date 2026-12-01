import SwiftUI
import simd

/// Что уже снято: 12 направлений вокруг, верх и низ по четвертям.
struct Coverage: Equatable {
    static let sectors = 12
    /// Что чаще всего остаётся неснятым, когда камера уже осмотрела все стороны.
    static let reminders = ["Кругом осмотрел. Проверь углы, пол и потолок", "Проёмы: сними обе боковые стороны и порог"]
    private(set) var seen = Set<Int>()
    private(set) var high = Set<Int>()
    private(set) var low = Set<Int>()
    private(set) var yaw = 0.0

    /// 0 это взгляд вдоль -Z, вправо угол растёт.
    static func angles(_ pose: simd_float4x4) -> (yaw: Double, pitch: Double) {
        let f = -pose.columns.2
        let around = atan2(Double(f.x), Double(-f.z))
        return (around < 0 ? around + 2 * .pi : around, asin(Double(max(-1, min(1, f.y)))))
    }

    mutating func look(_ pose: simd_float4x4) { yaw = Self.angles(pose).yaw }

    mutating func add(_ pose: simd_float4x4) {
        let a = Self.angles(pose)
        yaw = a.yaw
        seen.insert(Int(a.yaw / (2 * .pi) * Double(Self.sectors)) % Self.sectors)
        let quarter = Int(a.yaw / (.pi / 2)) % 4
        if a.pitch > 0.25 { high.insert(quarter) }
        if a.pitch < -0.35 { low.insert(quarter) }
    }

    var progress: Double { Double(seen.count + high.count + low.count) / Double(Self.sectors + 8) }
    var complete: Bool { seen.count == Self.sectors && high.count == 4 && low.count == 4 }

    private func turn(_ missing: [Int], of count: Int) -> Double? {
        missing.map { n -> Double in
            let d = (Double(n) + 0.5) / Double(count) * 2 * .pi - yaw
            return atan2(sin(d), cos(d))
        }.min { abs($0) < abs($1) }
    }

    var hint: String {
        if let d = turn((0..<Self.sectors).filter { !seen.contains($0) }, of: Self.sectors) {
            return d > 0 ? "Медленно веди камеру вправо" : "Медленно веди камеру влево"
        }
        func vertical(_ done: Set<Int>, _ ready: String) -> String? {
            guard let d = turn((0..<4).filter { !done.contains($0) }, of: 4) else { return nil }
            if abs(d) < .pi / 4 { return ready }
            return d > 0 ? "Повернись правее" : "Повернись левее"
        }
        return vertical(high, "Подними камеру к потолку") ?? vertical(low, "Опусти камеру к полу") ?? "Проверь все углы и нажми «Готово»"
    }
}

struct CoverageRing: View {
    let coverage: Coverage

    var body: some View {
        ZStack {
            ForEach(0..<Coverage.sectors, id: \.self) { n in
                Circle()
                    .trim(from: CGFloat(n) / CGFloat(Coverage.sectors) + 0.008, to: CGFloat(n + 1) / CGFloat(Coverage.sectors) - 0.008)
                    .stroke(coverage.seen.contains(n) ? Color.green : Color.white.opacity(0.4), lineWidth: 6)
            }
            .rotationEffect(.radians(-.pi / 2 - coverage.yaw))   // сверху то, куда смотрит камера
            // без процентов: круг знает только, куда смотрела камера, а не что снято
            Image(systemName: "arrow.triangle.2.circlepath.camera").font(.footnote.bold())
        }
        .frame(width: 58, height: 58)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Осмотрено сторон: \(coverage.seen.count) из \(Coverage.sectors)")
    }
}

struct PointKind: Identifiable {
    let name: String
    let layer: String
    let icon: String
    var id: String { name }
    static let all = [
        PointKind(name: "Розетка", layer: "electric", icon: "powerplug"),
        PointKind(name: "Выключатель", layer: "electric", icon: "lightswitch.on"),
        PointKind(name: "Щиток", layer: "electric", icon: "bolt"),
        PointKind(name: "Кран", layer: "water", icon: "drop"),
        PointKind(name: "Слив", layer: "sewer", icon: "arrow.down.circle"),
        PointKind(name: "Другое", layer: "notes", icon: "mappin"),
    ]
}

struct CloseButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 19, weight: .bold)).foregroundStyle(.black)
                .frame(width: 50, height: 50).background(.white, in: Circle()).shadow(color: .black.opacity(0.3), radius: 5)
        }
        .accessibilityLabel(label)
    }
}

struct Crosshair: View {
    var body: some View {
        Circle().stroke(.white, lineWidth: 2).frame(width: 22, height: 22)
            .overlay(Circle().fill(.white).frame(width: 4, height: 4)).shadow(radius: 2)
            .allowsHitTesting(false).accessibilityHidden(true)
            // луч идёт из центра всего экрана, кружок должен стоять там же
            .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
    }
}

/// Счётчик виден всю съёмку, чтобы лимит не кончился неожиданно.
struct PhotoBadge: View {
    let photos: PhotoLimit

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
            Text(verbatim: photos.text).monospacedDigit()
        }
        .font(.subheadline.bold()).foregroundStyle(photos.level == .soon ? .black : .white)
        .padding(.horizontal, 12).frame(height: 34)
        .background(photos.level == .full ? Color.red : photos.level == .soon ? .yellow : .black.opacity(0.62), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Фото " + photos.text))
    }
}

/// Висит до конца съёмки и один раз вибрирует: сначала когда фото мало, потом когда они кончились.
struct PhotoWarning: View {
    let photos: PhotoLimit

    var body: some View {
        Label(photos.warning, systemImage: photos.level == .full ? "exclamationmark.triangle.fill" : "photo")
            .font(.headline).foregroundStyle(photos.level == .full ? .white : .black)
            .padding(12).background(photos.level == .full ? Color.red : .yellow, in: RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("photo-limit")
            .onAppear { UINotificationFeedbackGenerator().notificationOccurred(photos.level == .full ? .error : .warning) }
            .onChange(of: photos.level) { _, level in
                if level == .full { UINotificationFeedbackGenerator().notificationOccurred(.error) }
            }
    }
}

/// Всё, что лежит поверх камеры. Одинаково для комнаты, улицы и автотеста.
struct CaptureChrome: View {
    let hint: String
    /// На участке вместо круга комнаты показываем, сколько пройдено.
    var walked: Double?
    var photos: PhotoLimit?
    let coverage: Coverage
    var video: VideoRecorder?
    var items: [ItemBody] = []
    var points = 0
    var marking = true
    let close: () -> Void
    let mark: (PointKind) -> Void
    let reference: (String) -> Void
    var undo: (() -> Void)?
    let done: () -> Void
    @StateObject private var torch = Torch()
    @StateObject private var battery = Battery()
    /// Для автотеста: в симуляторе вспышки нет.
    private var hasTorch: Bool { torch.available || isUITest }
    @State private var naming = false
    @State private var typed = "К"
    @State private var pending: String?

    var body: some View {
        ZStack {
            Crosshair()
            VStack(spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 10) {
                        CloseButton(label: "Закрыть съёмку", action: close)
                        if hasTorch {
                            RoundTool(icon: torch.on ? "flashlight.on.fill" : "flashlight.off.fill", active: torch.on,
                                      label: torch.on ? "Выключить фонарик" : "Включить фонарик") { torch.toggle() }
                        }
                        if let video { CaptureTools(video: video) }
                        if let video { VideoBadge(video: video) }
                        if let photos { PhotoBadge(photos: photos) }
                    }
                    Spacer(minLength: 0)
                    if !items.isEmpty {
                        FloorPlan(items: items, compact: true).frame(width: 150, height: 122)
                            .background(.white.opacity(0.88), in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.black).environment(\.colorScheme, .light).allowsHitTesting(false)
                    }
                }
                Spacer()
                if let photos, photos.level != .fine { PhotoWarning(photos: photos) }
                if let low = battery.low {
                    Label("Заряд \(low)%. Заканчивай или подключи зарядку", systemImage: "battery.25percent").font(.headline).foregroundStyle(.black)
                        .padding(12).background(.yellow, in: RoundedRectangle(cornerRadius: 14))
                }
                if let video {
                    ScreenProblem(screen: video.screen)
                    VideoProblem(video: video)
                }
                if !hint.isEmpty { Text(hint).font(.title3.bold()).multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityIdentifier("hint") }
                if let name = pending {
                    HStack {
                        Button("Отмена") { pending = nil }.buttonStyle(.bordered).tint(.white)
                        Button("Поставить \(name)") {
                            reference(name)
                            pending = nil
                        }
                        .buttonStyle(.borderedProminent).tint(.blue)
                    }
                    .controlSize(.large)
                }
                HStack {
                    Group {
                        if let walked {
                            VStack(spacing: 2) {
                                Text("\(Int(walked)) м").font(.title3.bold()).monospacedDigit()
                                Text("Пройдено").font(.caption.bold())
                            }
                        } else { CoverageRing(coverage: coverage) }
                    }
                    .frame(maxWidth: .infinity)
                    Button(action: done) {
                        Text("Готово").font(.headline).foregroundStyle(.black).lineLimit(1).minimumScaleFactor(0.7)
                            .frame(width: 124, height: 58).background(.white, in: Capsule())
                    }
                    Group {
                        if marking {
                            Menu {
                                ForEach(PointKind.all) { kind in
                                    Button { mark(kind) } label: { Label(kind.name, systemImage: kind.icon) }
                                }
                                if let undo, points > 0 {
                                    Button(role: .destructive, action: undo) { Label("Убрать последнюю", systemImage: "arrow.uturn.backward") }
                                }
                                Divider()
                                Button("Метка для совмещения") {
                                    typed = "К"
                                    naming = true
                                }
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "powerplug.fill").font(.title3)
                                    Text(points == 0 ? "Отметить" : "Отмечено \(points)").font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.7)
                                }
                                .frame(width: 96, height: 58).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Отметить")
                        } else { Color.clear.frame(height: 58) }
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(.vertical, 10).padding(.horizontal, 6)
                .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 22))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.bottom, 8)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)   // крупнее подсказка закрыла бы камеру
        }
        .onDisappear { torch.set(false) }
        .alert("Номер метки", isPresented: $naming) {
            TextField("К1", text: $typed)
            Button("Дальше") {
                let name = markName(typed)
                pending = name.isEmpty ? nil : name
            }
            Button("Отмена", role: .cancel) {}
        }
    }
}

/// Экран после «Готово» или при ошибке. Закрыть можно всегда.
struct CaptureStatus: View {
    let title: String
    var detail = ""
    var busy = false
    var retry: (() -> Void)?
    var leaveTitle = "Закрыть"
    var leave: (() -> Void)?

    var body: some View {
        VStack(spacing: 16) {
            if busy { ProgressView().controlSize(.large) }
            Text(title).font(.title2.bold()).multilineTextAlignment(.center)
            if !detail.isEmpty { Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            if let retry { Button("Повторить", action: retry).buttonStyle(BigButton()).frame(maxWidth: 260) }
            if let leave { Button(leaveTitle, action: leave).font(.headline).frame(minHeight: 48) }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.systemBackground))
    }
}

struct BigButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(Color.black.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: 12))
    }
}

extension View {
    /// Обычное окно по центру: диалог снизу на части экранов терялся за кнопками.
    func confirmLeave(_ shown: Binding<Bool>, remove: @escaping () -> Void) -> some View {
        alert("Выйти без сохранения?", isPresented: shown) {
            Button("Удалить съёмку", role: .destructive, action: remove)
            Button("Продолжить", role: .cancel) {}
        } message: {
            Text("Снятое удалится. Чтобы сохранить, нажми «Готово».")
        }
    }
}
