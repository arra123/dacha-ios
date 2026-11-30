import CoreImage
import Foundation
import ImageIO
import simd

/// Находит для каждого предмета лучший снимок, вырезает его и берёт оттуда цвет.
enum PhotoMatcher {
    private static let context = CIContext()

    struct View {
        let meta: FrameMeta
        let inverse: simd_double4x4

        init?(_ meta: FrameMeta) {
            guard meta.matrix.count == 4, meta.matrix.allSatisfy({ $0.count == 4 }) else { return nil }
            self.meta = meta
            inverse = simd_double4x4(rows: meta.matrix.map { SIMD4($0[0], $0[1], $0[2], $0[3]) }).inverse
        }

        /// Точка мира → пиксель снимка (начало слева сверху) и глубина в метрах.
        func project(_ p: SIMD3<Double>) -> (u: Double, v: Double, depth: Double)? {
            let c = inverse * SIMD4(p.x, p.y, p.z, 1)
            guard -c.z > 0.05 else { return nil }
            return (meta.cx + meta.fx * c.x / -c.z, meta.cy - meta.fy * c.y / -c.z, -c.z)
        }
    }

    struct Match {
        let view: View
        let rect: CGRect
        let center: CGPoint
        let depth: Double
        let score: Double
    }

    static func corners(_ item: ItemBody) -> [SIMD3<Double>] {
        guard let p = item.geometry.position, p.count == 3 else { return [] }
        let s = item.geometry.size ?? [0.2, 0.2, 0.2]
        guard s.count == 3 else { return [] }
        let bottom = item.kind == "box" ? p[1] : p[1] - s[1] / 2
        let yaw = item.geometry.yaw ?? 0
        var out: [SIMD3<Double>] = []
        for x in [-s[0] / 2, s[0] / 2] {
            for z in [-s[2] / 2, s[2] / 2] {
                for y in [bottom, bottom + s[1]] {
                    out.append(SIMD3(p[0] + cos(yaw) * x + sin(yaw) * z, y, p[2] - sin(yaw) * x + cos(yaw) * z))
                }
            }
        }
        return out
    }

    /// Чем целее предмет в кадре и ближе к центру, тем лучше.
    static func match(_ points: [SIMD3<Double>], _ view: View) -> Match? {
        guard !points.isEmpty else { return nil }
        let middle = points.reduce(SIMD3<Double>(repeating: 0), +) / Double(points.count)
        let shots = points.compactMap { view.project($0) }
        guard shots.count == points.count, let c = view.project(middle) else { return nil }
        let w = Double(view.meta.w), h = Double(view.meta.h)
        guard c.u > w * 0.1, c.u < w * 0.9, c.v > h * 0.1, c.v < h * 0.9, c.depth < 6 else { return nil }
        let us = shots.map(\.u), vs = shots.map(\.v)
        let rect = CGRect(x: us.min()!, y: vs.min()!, width: us.max()! - us.min()!, height: vs.max()! - vs.min()!)
        let seen = rect.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard rect.width > 1, rect.height > 1, !seen.isNull else { return nil }
        let visible = seen.width * seen.height / (rect.width * rect.height)
        let part = max(rect.width / w, rect.height / h)
        let off = hypot((c.u - w / 2) / w, (c.v - h / 2) / h)
        let score = visible * 1.5 - abs(min(part, 1.2) - 0.5) * 0.8 - off
        return Match(view: view, rect: rect, center: CGPoint(x: c.u, y: c.v), depth: c.depth, score: score)
    }

    /// Где луч через пиксель входит в коробку и выходит из неё. Расстояние вдоль оси камеры, как в карте глубины.
    static func ray(_ item: ItemBody, _ view: View, _ u: Double, _ v: Double) -> (near: Double, far: Double)? {
        guard let p = item.geometry.position, let s = item.geometry.size, p.count == 3, s.count == 3 else { return nil }
        let m = view.meta, world = view.inverse.inverse
        let eye = world.columns.3
        let d = world * SIMD4((u - m.cx) / m.fx, -(v - m.cy) / m.fy, -1, 0)
        let yaw = item.geometry.yaw ?? 0
        func local(_ x: Double, _ y: Double, _ z: Double) -> SIMD3<Double> {
            SIMD3(cos(yaw) * x - sin(yaw) * z, y, sin(yaw) * x + cos(yaw) * z)
        }
        let from = local(eye.x - p[0], eye.y - p[1] - s[1] / 2, eye.z - p[2]), dir = local(d.x, d.y, d.z)
        // толщина стены и проёма условная, поверхность посередине
        let flat = item.layer == "walls" || item.layer == "openings"
        let half = SIMD3(s[0] / 2, s[1] / 2, flat ? 0.001 : s[2] / 2)
        var near = 0.0, far = Double.infinity
        for k in 0..<3 {
            if abs(dir[k]) < 1e-9 {
                if abs(from[k]) > half[k] { return nil }
                continue
            }
            let a = (-half[k] - from[k]) / dir[k], b = (half[k] - from[k]) / dir[k]
            near = max(near, min(a, b))
            far = min(far, max(a, b))
        }
        return near < far && near > 0.05 ? (near, far) : nil
    }

    /// Сверяем глубину в нескольких точках: закрытый предмет и чужая поверхность не пройдут.
    /// seen nil: глубины нет. spots: где видна сама поверхность, там и берём цвет.
    private static func look(_ item: ItemBody, _ m: Match, _ holes: [ItemBody], _ dir: URL) -> (seen: Bool?, spots: [CGPoint]) {
        let meta = m.view.meta
        guard let name = meta.depth, let dw = meta.depthW, let dh = meta.depthH, dw > 0, dh > 0,
              let data = try? Data(contentsOf: dir.appendingPathComponent(name)), data.count == dw * dh * 2 else { return (nil, []) }
        func depth(_ u: Double, _ v: Double) -> Double? {
            let x = min(dw - 1, max(0, Int(u / Double(meta.w) * Double(dw)))), y = min(dh - 1, max(0, Int(v / Double(meta.h) * Double(dh))))
            let at = (y * dw + x) * 2
            let mm = Int(data[at]) | Int(data[at + 1]) << 8
            return mm == 0 ? nil : Double(mm) / 1000
        }
        if item.kind == "point" {
            guard let d = depth(m.center.x, m.center.y) else { return (nil, []) }
            return (abs(d - m.depth) < 0.15, [])
        }
        let frame = CGRect(x: 0, y: 0, width: Double(meta.w), height: Double(meta.h))
        let area = m.rect.intersection(frame.insetBy(dx: frame.width * 0.03, dy: frame.height * 0.03))
        guard !area.isNull else { return (nil, []) }
        var checked = 0, good = 0
        var spots: [CGPoint] = []
        for a in 1...6 {
            for b in 1...6 {
                let u = area.minX + area.width * Double(a) / 7, v = area.minY + area.height * Double(b) / 7
                guard let hit = ray(item, m.view, u, v), let d = depth(u, v) else { continue }
                if item.layer == "walls", holes.contains(where: { hole in
                    ray(hole, m.view, u, v).map { abs($0.near - hit.near) < 0.25 } ?? false
                }) { continue }
                checked += 1
                let surface = abs(d - hit.near) < (item.layer == "walls" ? 0.12 : 0.15)
                // у стола и стула между ножками видно насквозь, но ближе самого предмета ничего нет
                if surface || (item.layer == "furniture" && d > hit.near - 0.15 && d < hit.far + 0.1) { good += 1 }
                if surface { spots.append(CGPoint(x: u, y: v)) }
            }
        }
        guard checked >= 3 else { return (nil, []) }
        return (Double(good) / Double(checked) >= 0.6, spots.count >= 3 ? spots : [])
    }

    static func frames(_ dir: URL) -> [View] {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(PhotoPack.list)) else { return [] }
        return data.split(separator: 0x0A).compactMap { line in
            (try? JSONDecoder().decode(FrameMeta.self, from: Data(line))).flatMap { View($0) }
        }
    }

    /// Возвращает цвета: номер предмета → #rrggbb.
    static func run(photos: URL, items: [ItemBody], crops: URL, thumb: URL) -> [Int: String] {
        let views = frames(photos)
        guard !views.isEmpty else { return [:] }
        try? FileManager.default.createDirectory(at: crops, withIntermediateDirectories: true)
        var colors: [Int: String] = [:]
        let holes = items.filter { $0.layer == "openings" && $0.kind == "box" }
        for (index, item) in items.enumerated() where item.kind == "box" || item.kind == "point" {
            autoreleasepool {
                let points = corners(item)
                let best = views.compactMap { match(points, $0) }.sorted { $0.score > $1.score }.prefix(10)
                var chosen: Match?
                var unsure: Match?
                var spots: [CGPoint] = []
                for m in best {
                    let state = look(item, m, holes, photos)
                    if state.seen == true {
                        chosen = m
                        spots = state.spots
                        break
                    }
                    if state.seen == nil, unsure == nil { unsure = m }
                }
                guard let m = chosen ?? unsure,
                      let image = CIImage(contentsOf: photos.appendingPathComponent(m.view.meta.image)) else { return }
                let pad = max(m.rect.width, m.rect.height) * 0.15 + 20
                if let jpeg = cut(image, m.rect.insetBy(dx: -pad, dy: -pad), 1000) {
                    try? jpeg.write(to: crops.appendingPathComponent("\(index).jpg"), options: .atomic)
                }
                // цвет только там, где глубина подтвердила саму поверхность
                if chosen != nil, !spots.isEmpty, item.layer == "walls" || item.layer == "furniture" {
                    colors[index] = median(spots.compactMap { average(image, $0, 10) })
                }
            }
        }
        if let image = CIImage(contentsOf: photos.appendingPathComponent(views[views.count / 2].meta.image)),
           let jpeg = cut(image, image.extent, 700) {
            try? jpeg.write(to: thumb, options: .atomic)
        }
        return colors
    }

    /// rect в координатах снимка, начало слева сверху. Телефон держат вертикально, поэтому вырезку поворачиваем.
    private static func cut(_ image: CIImage, _ rect: CGRect, _ side: CGFloat) -> Data? {
        let flipped = CGRect(x: rect.minX, y: image.extent.height - rect.maxY, width: rect.width, height: rect.height)
        let area = flipped.intersection(image.extent)
        guard !area.isNull, area.width > 4, area.height > 4, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let k = min(1, side / max(area.width, area.height))
        let out = image.cropped(to: area).transformed(by: CGAffineTransform(scaleX: k, y: k)).oriented(.right)
        return context.jpegRepresentation(of: out, colorSpace: space,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.82])
    }

    /// Медиана не портится от картины или выключателя в одной из точек.
    static func median(_ list: [[UInt8]]) -> String? {
        guard !list.isEmpty else { return nil }
        let c = (0..<3).map { k in list.map { $0[k] }.sorted()[list.count / 2] }
        return String(format: "#%02x%02x%02x", c[0], c[1], c[2])
    }

    private static func average(_ image: CIImage, _ c: CGPoint, _ r: CGFloat) -> [UInt8]? {
        let area = CGRect(x: c.x - r, y: image.extent.height - c.y - r, width: r * 2, height: r * 2).intersection(image.extent)
        guard !area.isNull, let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: area),
        ]), let out = filter.outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        context.render(out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return Array(px.prefix(3))
    }
}
