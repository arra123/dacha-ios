import SceneKit
import UIKit

extension UIColor {
    convenience init?(hex: String?) {
        guard let hex, hex.count == 7, let v = Int(hex.dropFirst(), radix: 16) else { return nil }
        self.init(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }

    /// Светлее или темнее: k 1 оставляет цвет как есть.
    func tone(_ k: CGFloat) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return UIColor(red: min(1, r * k), green: min(1, g * k), blue: min(1, b * k), alpha: a)
    }
}

/// Узнаваемые предметы вместо коробок. Габариты всегда те, что намерил лидар.
/// Начало координат внизу посередине, спинка у -Z, лицо к +Z.
@MainActor
struct Furniture {
    let root = SCNNode()
    let w: Double, h: Double, d: Double
    let color: UIColor

    private func add(_ x: ClosedRange<Double>, _ y: ClosedRange<Double>, _ z: ClosedRange<Double>,
                     _ paint: UIColor, round: Double = 0.006, alpha: CGFloat = 1) {
        let s = (x.upperBound - x.lowerBound, y.upperBound - y.lowerBound, z.upperBound - z.lowerBound)
        guard s.0 > 0.001, s.1 > 0.001, s.2 > 0.001 else { return }
        let box = SCNBox(width: s.0, height: s.1, length: s.2, chamferRadius: min(round, min(s.0, s.1, s.2) / 2.1))
        box.firstMaterial?.diffuse.contents = paint
        box.firstMaterial?.transparency = alpha
        let node = SCNNode(geometry: box)
        node.position = SCNVector3((x.lowerBound + x.upperBound) / 2, (y.lowerBound + y.upperBound) / 2, (z.lowerBound + z.upperBound) / 2)
        node.castsShadow = alpha == 1
        root.addChildNode(node)
    }

    private func span(_ a: Double, _ b: Double) -> ClosedRange<Double> { min(a, b)...max(a, b) }
    private var dark: UIColor { UIColor(white: 0.16, alpha: 1) }
    private var metal: UIColor { UIColor(white: 0.62, alpha: 1) }

    private func legs(_ top: Double, _ t: Double, _ paint: UIColor) {
        for x in [-w / 2, w / 2 - t] {
            for z in [-d / 2, d / 2 - t] { add(span(x, x + t), span(0, top), span(z, z + t), paint) }
        }
    }

    /// Дверцы, у низкой мебели ящики.
    private func fronts() {
        let t = min(0.02, d / 4), gap = 0.004
        add(span(-w / 2, w / 2), span(0, h), span(-d / 2, d / 2 - t), color.tone(0.82), round: 0.002)
        if h > 1.15 || w < 0.45 {
            let n = max(1, Int((w / 0.5).rounded())), step = w / Double(n)
            for i in 0..<n {
                let x = -w / 2 + Double(i) * step
                add(span(x + gap, x + step - gap), span(0.06, h - gap), span(d / 2 - t, d / 2 - 0.001), color)
                let edge = i % 2 == 0 ? x + step - 0.05 : x + 0.035
                add(span(edge, edge + 0.014), span(h * 0.45, h * 0.45 + min(0.2, h * 0.2)), span(d / 2 - 0.002, d / 2 + 0.012), metal)
            }
        } else {
            let n = max(1, Int((h / 0.25).rounded())), step = h / Double(n)
            for i in 0..<n {
                let y = Double(i) * step
                add(span(-w / 2 + gap, w / 2 - gap), span(y + gap, y + step - gap), span(d / 2 - t, d / 2 - 0.001), color)
                add(span(-min(0.08, w / 4), min(0.08, w / 4)), span(y + step * 0.72, y + step * 0.72 + 0.014),
                    span(d / 2 - 0.002, d / 2 + 0.012), metal)
            }
        }
    }

    private func appliance(_ glass: Bool) {
        add(span(-w / 2, w / 2), span(0, h), span(-d / 2, d / 2), color, round: 0.012)
        let front = d / 2
        add(span(-w / 2 + 0.02, w / 2 - 0.02), span(h * 0.86, h * 0.97), span(front, front + 0.004), dark)
        if glass {
            add(span(-w * 0.4, w * 0.4), span(h * 0.2, h * 0.7), span(front, front + 0.006), dark, round: 0.003)
            add(span(-w * 0.4, w * 0.4), span(h * 0.76, h * 0.78), span(front, front + 0.03), metal)
        } else {
            let ring = SCNNode(geometry: SCNTorus(ringRadius: min(w, h) * 0.26, pipeRadius: 0.022))
            ring.geometry?.firstMaterial?.diffuse.contents = metal
            ring.eulerAngles.x = .pi / 2
            ring.position = SCNVector3(0, h * 0.45, front)
            root.addChildNode(ring)
            let hole = SCNNode(geometry: SCNCylinder(radius: min(w, h) * 0.25, height: 0.01))
            hole.geometry?.firstMaterial?.diffuse.contents = dark
            hole.eulerAngles.x = .pi / 2
            hole.position = SCNVector3(0, h * 0.45, front)
            root.addChildNode(hole)
        }
    }

    func build(_ name: String) -> SCNNode {
        let l = -w / 2, r = w / 2, back = -d / 2, front = d / 2
        switch name {
        case "Стол" where h > 0.25:
            let t = min(0.04, h / 5)
            add(span(l, r), span(h - t, h), span(back, front), color)
            legs(h - t, min(0.06, w / 6, d / 6), color.tone(0.72))
        case "Стул" where h > 0.6:
            let seat = min(0.46, h * 0.55), t = min(0.035, d / 6)
            add(span(l, r), span(seat - 0.04, seat), span(back, front), color, round: 0.015)
            add(span(l, r), span(seat + (h - seat) * 0.25, h), span(back, back + t), color, round: 0.015)
            legs(seat - 0.04, t, color.tone(0.6))
            for x in [l, r - t] { add(span(x, x + t), span(seat, h), span(back, back + t), color.tone(0.6)) }
        case "Диван" where h > 0.5:
            let seat = min(0.45, h * 0.55), arm = min(0.2, w * 0.12), b = min(0.28, d * 0.32)
            add(span(l, r), span(0.06, seat - 0.12), span(back, front), color.tone(0.85), round: 0.03)
            add(span(l, r), span(0.06, h), span(back, back + b), color.tone(0.92), round: 0.05)
            for x in [l, r - arm] { add(span(x, x + arm), span(0.06, min(h, seat + 0.18)), span(back, front), color.tone(0.92), round: 0.05) }
            let n = max(1, Int(((w - 2 * arm) / 0.75).rounded())), step = (w - 2 * arm) / Double(n)
            for i in 0..<n {
                let x = l + arm + Double(i) * step
                add(span(x + 0.006, x + step - 0.006), span(seat - 0.13, seat), span(back + b, front), color, round: 0.04)
            }
        case "Кровать" where h > 0.2:
            // длинная сторона кровати может идти и вдоль ширины: изголовье ставим у короткой стороны
            let along = d >= w, long = max(w, d), short = min(w, d)
            let body = SCNNode()
            let top = h > 0.75 ? 0.5 : max(0.2, h - 0.1)
            let inner = Furniture(w: short, h: h, d: long, color: color)
            inner.add(span(-short / 2, short / 2), span(0.05, top * 0.55), span(-long / 2, long / 2), UIColor(hex: "#9a7a58") ?? color, round: 0.01)
            inner.add(span(-short / 2 + 0.02, short / 2 - 0.02), span(top * 0.55, top - 0.04), span(-long / 2 + 0.03, long / 2 - 0.02),
                      UIColor(white: 0.95, alpha: 1), round: 0.05)
            inner.add(span(-short / 2 + 0.005, short / 2 - 0.005), span(top * 0.6, top), span(-long / 2 + long * 0.3, long / 2 - 0.005), color, round: 0.05)
            inner.add(span(-short / 2, short / 2), span(0, h), span(-long / 2, -long / 2 + 0.04), UIColor(hex: "#8a6a4a") ?? color, round: 0.01)
            let pillows = short > 1.25 ? 2 : 1, wide = short / Double(pillows)
            for i in 0..<pillows {
                let x = -short / 2 + Double(i) * wide
                inner.add(span(x + 0.08, x + wide - 0.08), span(top - 0.05, min(h, top + 0.07)),
                          span(-long / 2 + 0.07, -long / 2 + min(0.5, long * 0.25)), .white, round: 0.05)
            }
            body.addChildNode(inner.root)
            if !along { inner.root.eulerAngles.y = .pi / 2 }
            root.addChildNode(body)
        case "Холодильник" where h > 0.5:
            add(span(l, r), span(0, h), span(back, front - 0.03), color.tone(0.9), round: 0.015)
            let cut = h * 0.36
            add(span(l, r), span(0.04, cut - 0.005), span(front - 0.03, front), color, round: 0.015)
            add(span(l, r), span(cut + 0.005, h), span(front - 0.03, front), color, round: 0.015)
            add(span(r - 0.06, r - 0.045), span(cut + 0.08, cut + 0.5), span(front, front + 0.025), metal)
            add(span(r - 0.06, r - 0.045), span(cut - 0.4, cut - 0.08), span(front, front + 0.025), metal)
        case "Стиральная машина": appliance(false)
        case "Духовка", "Посудомойка": appliance(true)
        case "Плита":
            appliance(true)
            for x in [-w / 4, w / 4] {
                for z in [-d / 4, d / 4] {
                    let ring = SCNNode(geometry: SCNCylinder(radius: min(w, d) * 0.16, height: 0.008))
                    ring.geometry?.firstMaterial?.diffuse.contents = dark
                    ring.position = SCNVector3(x, h + 0.004, z)
                    root.addChildNode(ring)
                }
            }
        case "Шкаф": fronts()
        case "Телевизор":
            add(span(l, r), span(0, h), span(back, front), dark, round: 0.01)
            add(span(l + 0.015, r - 0.015), span(0.015, h - 0.015), span(front, front + 0.002), UIColor(white: 0.05, alpha: 1))
        case "Ванна" where h > 0.3:
            let t = min(0.07, w / 6, d / 6)
            add(span(l, r), span(0, h * 0.35), span(back, front), color, round: 0.02)
            for x in [l, r - t] { add(span(x, x + t), span(0, h), span(back, front), color, round: 0.03) }
            for z in [back, front - t] { add(span(l, r), span(0, h), span(z, z + t), color, round: 0.03) }
        case "Раковина":
            let t = min(0.04, w / 6, d / 6), low = max(0, h - 0.18)
            if low > 0.1 { add(span(-w * 0.2, w * 0.2), span(0, low), span(back, back + d * 0.5), color.tone(0.95), round: 0.04) }
            add(span(l, r), span(low, low + (h - low) * 0.4), span(back, front), color, round: 0.02)
            for x in [l, r - t] { add(span(x, x + t), span(low, h), span(back, front), color, round: 0.02) }
            for z in [back, front - t] { add(span(l, r), span(low, h), span(z, z + t), color, round: 0.02) }
            add(span(-0.012, 0.012), span(h, h + 0.14), span(back + t, back + t + 0.024), metal)
        case "Унитаз" where h > 0.5:
            let seat = min(0.42, h * 0.6)
            add(span(-w * 0.3, w * 0.3), span(0, seat - 0.04), span(back + d * 0.2, front - d * 0.12), color, round: 0.05)
            add(span(l, r), span(seat - 0.06, seat), span(back + d * 0.25, front), color, round: 0.03)
            add(span(l, r), span(seat - 0.06, h), span(back, back + d * 0.26), color, round: 0.03)
        case "Лестница" where h > 0.3:
            let n = max(2, Int((h / 0.17).rounded()))
            for i in 0..<n {
                let z = front - d * Double(i) / Double(n)
                add(span(l, r), span(0, h * Double(i + 1) / Double(n)), span(back, z), color)
            }
        default:
            add(span(l, r), span(0, h), span(back, front), color, round: 0.015)
        }
        return root
    }

    /// Окно, дверь или проём. Глубина условная, одинаковая для всех.
    func opening(_ name: String) -> SCNNode {
        let l = -w / 2, r = w / 2, f = min(0.06, w / 6, h / 6), z = span(-0.035, 0.035)
        let frame = UIColor(white: 0.97, alpha: 1)
        if name != "Окно" { // у двери порога нет
            let paint = name == "Дверь" ? UIColor(hex: "#b08d69") ?? frame : frame
            add(span(l, l + f), span(0, h), z, paint.tone(0.85))
            add(span(r - f, r), span(0, h), z, paint.tone(0.85))
            add(span(l + f, r - f), span(h - f, h), z, paint.tone(0.85))
            if name == "Дверь" {
                add(span(l + f, r - f), span(0.01, h - f), span(-0.02, 0.02), paint)
                for side in [-1.0, 1.0] {
                    add(span(r - f - 0.16, r - f - 0.05), span(h * 0.48, h * 0.48 + 0.02), span(side * 0.02, side * 0.06), metal)
                }
            } else { // сквозь проём видно, но нажать на него можно
                add(span(l + f, r - f), span(0, h - f), span(-0.004, 0.004), UIColor(white: 0.3, alpha: 1), alpha: 0.25)
            }
            return root
        }
        for x in [l, r - f] { add(span(x, x + f), span(0, h), z, frame) }
        for y in [0, h - f] { add(span(l, r), span(y, y + f), z, frame) }
        let parts = max(1, Int((w / 0.75).rounded()))
        for i in 1..<max(2, parts) where parts > 1 {
            let x = l + w * Double(i) / Double(parts)
            add(span(x - f / 2, x + f / 2), span(f, h - f), z, frame)
        }
        add(span(l + f, r - f), span(f, h - f), span(-0.006, 0.006), UIColor(red: 0.62, green: 0.83, blue: 0.96, alpha: 1), alpha: 0.75)
        add(span(l - 0.04, r + 0.04), span(-0.03, 0), span(-0.14, 0.14), frame)
        return root
    }

    /// Доски пола. Рисуем один раз, картинка повторяется каждый метр.
    static let planks: UIImage = {
        let side: CGFloat = 512, rows = 6
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: {
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            return f
        }()).image { c in
            for row in 0..<rows {
                let height = side / CGFloat(rows), y = CGFloat(row) * height
                let shade = 0.93 + CGFloat((row * 37) % 11) / 100
                UIColor(red: 0.79 * shade, green: 0.68 * shade, blue: 0.54 * shade, alpha: 1).setFill()
                c.fill(CGRect(x: 0, y: y, width: side, height: height))
                UIColor(red: 0.45, green: 0.35, blue: 0.25, alpha: 0.10).setFill()
                for k in 0..<7 {
                    let v = CGFloat((row * 53 + k * 29) % 100) / 100
                    c.fill(CGRect(x: 0, y: y + v * height, width: side, height: 1 + CGFloat(k % 2)))
                }
                UIColor(red: 0.35, green: 0.26, blue: 0.18, alpha: 0.55).setFill()
                c.fill(CGRect(x: 0, y: y, width: side, height: 2))
                c.fill(CGRect(x: CGFloat((row * 197) % 512), y: y, width: 2, height: height))
            }
        }
    }()
}

/// Прячет окна и двери тех стен, на которые смотрим снаружи: сами стены с этой стороны не видны.
final class Facing: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    struct Part {
        let node: SCNNode
        let at: simd_float3
        let inward: simd_float3
    }

    private let parts: [Part]
    init(_ parts: [Part]) { self.parts = parts }

    func renderer(_ renderer: any SCNSceneRenderer, updateAtTime time: TimeInterval) {
        guard let eye = renderer.pointOfView?.presentation.simdWorldPosition else { return }
        for p in parts {
            let hidden = simd_dot(eye - p.at, p.inward) < 0
            if p.node.isHidden != hidden { p.node.isHidden = hidden }
        }
    }
}
