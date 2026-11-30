#if targetEnvironment(simulator)
import SwiftUI
import simd

// В симуляторе нет камеры и лидара. Здесь только экраны, чтобы проверить кнопки и переходы.
enum Device {
    static let canScan = true
}

enum RoomBuild {
    static func run(raw: URL, usdz: URL) async throws -> [ItemBody] { throw AppError("В симуляторе съёмки нет") }
}

struct RoomScanScreen: View {
    let saved: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var leaving = false
    @State private var points = 0

    private var coverage: Coverage {
        var c = Coverage()
        for n in 0..<5 {
            let a = Float(n) * 0.5 + 0.2
            c.add(simd_float4x4(simd_quatf(angle: -a, axis: SIMD3<Float>(0, 1, 0))))
        }
        return c
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [.gray, .brown], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            CaptureChrome(hint: coverage.hint, coverage: coverage, items: Demo.room.lines, points: points,
                          close: { leaving = true }, mark: { _ in points += 1 }, reference: { _ in }, undo: { points -= 1 }, done: { saved(Demo.room.id) })
        }
        .confirmLeave($leaving) { dismiss() }
    }
}

struct MeshScanScreen: View {
    let saved: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var leaving = false

    var body: some View {
        ZStack {
            LinearGradient(colors: [.cyan, .green], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            CaptureChrome(hint: "", walked: 42, photos: PhotoLimit(count: 850, limit: 1000), coverage: Coverage(),
                          close: { leaving = true }, mark: { _ in }, reference: { _ in }, done: { saved(Demo.room.id) })
        }
        .confirmLeave($leaving) { dismiss() }
    }
}
#endif
