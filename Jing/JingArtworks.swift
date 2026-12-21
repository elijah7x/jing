import AppKit
import SwiftUI

// MARK: - 玄墨 · 黛青 · 影青

private struct ZenArtPalette {
    let ink: Color
    let mist: Color
    let mistSoft: Color
    let frost: Color
    let celadon: Color
    let porcelain: Color
    let amberStar: Color

    let cacheStroke: Color
    let cacheText: Color
    let personalStroke: Color
    let personalText: Color
    let hairline: Color
    let hairlineStrong: Color
    let etch: Color
    let etchOpacity: Double

    private static func srgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1.0) -> Color {
        Color(.sRGB, red: r / 255.0, green: g / 255.0, blue: b / 255.0, opacity: a)
    }

    static func resolve(_ scheme: ColorScheme) -> ZenArtPalette {
        if scheme == .dark {
            return ZenArtPalette(
                ink: srgb(233, 239, 236),
                mist: srgb(169, 192, 201),
                mistSoft: srgb(188, 204, 211),
                frost: .white,
                celadon: srgb(143, 192, 187),
                porcelain: srgb(182, 219, 211),
                amberStar: srgb(237, 154, 106),
                cacheStroke: srgb(143, 192, 187),
                cacheText: srgb(175, 219, 212),
                personalStroke: srgb(228, 178, 100),
                personalText: srgb(238, 196, 128),
                hairline: srgb(186, 200, 216, 0.20),
                hairlineStrong: srgb(186, 200, 216, 0.30),
                etch: srgb(186, 200, 216),
                etchOpacity: 0.29
            )
        }

        return ZenArtPalette(
            ink: srgb(34, 44, 48),
            mist: srgb(67, 88, 105),
            mistSoft: srgb(126, 150, 159),
            frost: .white,
            celadon: srgb(72, 127, 131),
            porcelain: srgb(132, 188, 183),
            amberStar: srgb(179, 80, 49),
            cacheStroke: srgb(67, 124, 129),
            cacheText: srgb(41, 90, 96),
            personalStroke: srgb(206, 150, 68),
            personalText: srgb(164, 114, 44),
            hairline: srgb(138, 150, 164, 0.22),
            hairlineStrong: srgb(138, 150, 164, 0.30),
            etch: srgb(48, 68, 78),
            etchOpacity: 0.32
        )
    }
}

// MARK: - 毛笔 · sampled once along the spine, then split across the nib

private struct SumiBrushGeometry {
    typealias Point = (CGFloat, CGFloat)

    private struct Sample {
        let point: CGPoint
        let normal: CGPoint
        let t: CGFloat
        let radius: CGFloat
        let grain: CGFloat

        func edge(_ distance: CGFloat, slant: CGFloat = 0) -> CGPoint {
            CGPoint(x: point.x + normal.x * distance + normal.y * slant,
                    y: point.y + normal.y * distance - normal.x * slant)
        }
    }

    private let samples: [Sample]
    private let width: CGFloat
    private let pressed: Bool

    // The last few samples belong only to the loose hairs beyond the tip.
    private init(width: CGFloat, pressed: Bool, steps: Int, seed: CGFloat,
                 spine: (CGFloat) -> CGPoint) {
        self.width = width
        self.pressed = pressed
        let count = pressed ? steps + steps / 16 : steps
        let points = (0...count).map { spine(CGFloat($0) / CGFloat(steps)) }
        var result: [Sample] = []
        result.reserveCapacity(count + 1)
        for i in 0...count {
            let t = CGFloat(i) / CGFloat(steps)
            let a = points[max(0, i - 1)]
            let b = points[min(count, i + 1)]
            let length = max(0.001, hypot(b.x - a.x, b.y - a.y))
            let normal = CGPoint(x: (a.y - b.y) / length, y: (b.x - a.x) / length)
            let grain = sin(53 * t + seed) + 0.58 * sin(121 * t - seed) + 0.38 * cos(219 * t)
            let pressure: CGFloat
            if pressed {
                let lift = 1 - 0.36 * t - 0.64 * t * t
                pressure = max(0, lift) * (1 + 0.19 * sin(12 * t) - 0.08 * sin(21 * t))
            } else {
                pressure = max(0, sin(.pi * t)) * (1 + 0.21 * sin(8 * t + seed))
            }
            let radius = width * 0.5 * pressure * (1 + 0.045 * grain)
            result.append(Sample(point: points[i], normal: normal, t: t, radius: radius, grain: grain))
        }
        samples = result
    }

    // One starting point followed by (control, control, end) triples.
    static func curve(_ knots: [Point], width: CGFloat, pressed: Bool = false) -> Self {
        let segments = (knots.count - 1) / 3
        precondition(segments > 0 && knots.count == segments * 3 + 1)
        return Self(width: width, pressed: pressed, steps: segments * (pressed ? 64 : 32),
                    seed: knots[0].1) { t in
            let position = t * CGFloat(segments)
            let index = min(Int(position), segments - 1)
            let j = index * 3
            let v = position - CGFloat(index)
            let u = 1 - v
            func bezier(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat {
                let first = u * u * (u * a + 3 * v * b)
                return first + v * v * (3 * u * c + v * d)
            }
            let a = knots[j], b = knots[j + 1], c = knots[j + 2], d = knots[j + 3]
            let drift = min(0.65, width * 0.09) * (sin(14 * t + knots[0].1) + 0.32 * sin(35 * t))
            return CGPoint(x: bezier(a.0, b.0, c.0, d.0), y: bezier(a.1, b.1, c.1, d.1) + drift)
        }
    }

    static func arc(center: CGPoint, rx: CGFloat, ry: CGFloat, from: CGFloat, to: CGFloat,
                    width: CGFloat, pressed: Bool = false) -> Self {
        Self(width: width, pressed: pressed, steps: pressed ? 128 : 80, seed: from) { t in
            let a = (from + (to - from) * t) * .pi / 180
            let wobble = 0.019 * sin(3 * a + 0.4) + 0.011 * cos(5 * a) + 0.006 * sin(9 * a)
            let radius = 1 + wobble
            return CGPoint(x: center.x + rx * radius * cos(a),
                           y: center.y + ry * radius * sin(a) + 0.14 * sin(17 * t))
        }
    }

    private func outline(scale: CGFloat = 1, offset: CGFloat = 0, hair: Int? = nil) -> Path {
        var path = Path()
        var reverse: [CGPoint] = []
        reverse.reserveCapacity(samples.count)
        for s in samples {
            var r = s.radius * scale
            var shift = s.radius * offset
            var skew: CGFloat = 0
            if let hair {
                let n = CGFloat(hair)
                let start = 0.06 + n * 0.105
                let end: CGFloat = pressed ? 1.015 + 0.015 * n : 0.94
                let u = (s.t - start) / (end - start)
                guard u >= 0 && u <= 1 else { continue }
                let side: CGFloat = hair == 1 ? -1 : 1
                let fan = (0.10 + n * 0.095) * u + 0.055 * sin(10 * u + n)
                shift = side * (0.89 * s.radius + (pressed ? width * fan : 0.64 * sin(.pi * u)))
                let split = max(0, 0.78 + 0.43 * s.grain + 0.34 * sin(32 * u + n))
                r = min(0.63, width * 0.16) * sin(.pi * u) * split / (1 + 0.23 * n)
            } else {
                if s.t > 1 { break }
                shift += min(r, 4) * 0.055 * s.grain
                if pressed { skew = -0.52 * r * max(0, 1 - 14 * s.t) }
            }
            let left = s.edge(shift + r, slant: skew)
            if reverse.isEmpty { path.move(to: left) } else { path.addLine(to: left) }
            reverse.append(s.edge(shift - r, slant: -skew))
        }
        for point in reverse.reversed() { path.addLine(to: point) }
        if pressed, hair == nil, let head = samples.first {
            path.addQuadCurve(to: head.edge(head.radius * (scale + offset), slant: -0.52 * head.radius * scale),
                              control: head.edge(head.radius * offset, slant: -1.05 * head.radius))
        }
        path.closeSubpath()
        return path
    }

    func wisp(in ctx: inout GraphicsContext, color: Color, echo: Bool = true) {
        ctx.fill(outline(), with: .color(color))
        if echo { ctx.fill(outline(hair: 0), with: .color(color.opacity(0.48))) }
    }

    func wash(in ctx: inout GraphicsContext, color: Color) {
        let body = outline()
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 4))
            layer.fill(body, with: .color(color))
        }
        ctx.fill(body, with: .color(color.opacity(0.38)))
        ctx.fill(outline(scale: 0.19, offset: -0.84), with: .color(color.opacity(0.44)))
    }

    func paint(in ctx: inout GraphicsContext, palette: ZenArtPalette, hairs: Int, strength: Double) {
        guard let start = samples.first, let end = samples.last else { return }
        let ink = palette.ink.opacity(strength)
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 2.8))
            layer.fill(outline(scale: 1.65), with: .color(palette.mist.opacity(0.26)))
        }
        ctx.fill(outline(scale: 1.08, offset: -0.32), with: .color(palette.celadon.opacity(0.38)))
        let tones = Gradient(colors: [ink, palette.mist.opacity(0.82), ink.opacity(0.86), palette.mist.opacity(0.48)])
        ctx.fill(outline(), with: .linearGradient(tones, startPoint: start.point, endPoint: end.point))
        ctx.fill(outline(scale: 0.38, offset: 0.53), with: .color(ink.opacity(0.38)))
        for i in 0..<hairs {
            ctx.fill(outline(hair: i), with: .color(ink.opacity(0.75 - 0.105 * Double(i))))
        }
    }

    static func etching(in ctx: inout GraphicsContext, page: JingPage, palette: ZenArtPalette,
                        compact: Bool = false) {
        let ink = palette.etch.opacity(palette.etchOpacity)
        switch page {
        case .clean:
            let waves: [[Point]] = compact ? [
                [(1, 4), (12, 0), (18, 6), (35, 2)],
                [(4, 8), (11, 5), (21, 9), (29, 6)]
            ] : [
                [(8, 8), (36, -2), (56, 10), (92, 3)],
                [(1, 14), (23, 6), (41, 10), (56, 12), (71, 14), (90, 11), (111, 6)],
                [(17, 20), (41, 14), (62, 23), (99, 15)]
            ]
            for (i, knots) in waves.enumerated() {
                let main = i == (compact ? 0 : 1)
                let width: CGFloat = main ? 2.1 : 1.45
                curve(knots, width: compact ? width * 0.76 : width)
                    .wisp(in: &ctx, color: main ? ink : ink.opacity(0.62))
            }
        case .uninstall:
            for i in 0..<(compact ? 2 : 3) {
                let n = CGFloat(i)
                let center = compact ? CGPoint(x: 16 + n, y: 10) : CGPoint(x: 54 + 2 * n, y: 25)
                let rx: CGFloat = compact ? 11 + 6 * n : 24 + 14 * n
                let ry: CGFloat = compact ? 4 + 4 * n : 9 + 6.8 * n
                arc(center: center, rx: rx, ry: ry, from: 190, to: 352 - n * 4,
                    width: (compact ? 1.65 : 2.12) - 0.28 * n)
                    .wisp(in: &ctx, color: ink.opacity(1 - 0.21 * Double(i)))
            }
        }
    }
}

// MARK: - 净 · 墨风拂尘

enum CleanHeroPhase: Equatable, Sendable {
    case idle
    case scanning
    case spotless
}

@MainActor
struct KaresansuiCleanHeroView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let phase: CleanHeroPhase
    @State private var hovered = false

    init(phase: CleanHeroPhase) {
        self.phase = phase
    }

    var body: some View {
        let palette = ZenArtPalette.resolve(scheme)

        Group {
            if phase == .scanning && !reduceMotion {
                TimelineView(.animation) { timeline in
                    renderComposition(
                        palette: palette,
                        time: timeline.date.timeIntervalSinceReferenceDate
                    )
                }
            } else {
                renderComposition(palette: palette, time: nil)
            }
        }
        .frame(width: 280, height: 168)
        .onHover { isInside in
            hovered = isInside
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("净 · 流岚拂净")
    }

    private var horizontalDissolveMask: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.0),
                .init(color: .clear, location: 0.06),
                .init(color: .white.opacity(0.88), location: 0.24),
                .init(color: .white, location: 0.50),
                .init(color: .white.opacity(0.88), location: 0.76),
                .init(color: .clear, location: 0.94),
                .init(color: .clear, location: 1.0)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    @ViewBuilder
    private func renderComposition(palette: ZenArtPalette, time: TimeInterval?) -> some View {
        let idleHoverActive = phase == .idle && hovered && !reduceMotion

        ZStack {
            Canvas { ctx, _ in
                drawAmbientBreathHalo(in: &ctx, palette: palette, time: time)
            }

            Canvas { ctx, _ in
                drawMist(in: &ctx, palette: palette, time: time)
            }
            .mask(horizontalDissolveMask)

            Canvas { ctx, _ in
                drawWind(
                    in: &ctx,
                    palette: palette,
                    time: time,
                    brightened: idleHoverActive
                )
            }
            .offset(y: idleHoverActive ? -2.0 : 0.0)
            .animation(
                reduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.34),
                value: idleHoverActive
            )
        }
    }

    private func drawAmbientBreathHalo(
        in ctx: inout GraphicsContext,
        palette: ZenArtPalette,
        time: TimeInterval?
    ) {
        let breath: Double
        if let time, phase == .scanning {
            breath = 0.90 + 0.14 * (0.5 + 0.5 * sin(time * 1.4))
        } else {
            breath = 1.0
        }

        let isSpotless = phase == .spotless
        let isDark = scheme == .dark

        // Broad atmospheric frost-mist cushion
        ctx.drawLayer { layer in
            layer.translateBy(x: 138, y: 84)
            layer.scaleBy(x: 122, y: 66)
            let frostCore = (isSpotless ? (isDark ? 0.10 : 0.24) : (isDark ? 0.06 : 0.16)) * breath
            let porcelainMid = (isSpotless ? (isDark ? 0.14 : 0.14) : (isDark ? 0.09 : 0.10)) * breath
            let grad = Gradient(stops: [
                .init(color: palette.frost.opacity(frostCore), location: 0.0),
                .init(color: palette.porcelain.opacity(porcelainMid), location: 0.42),
                .init(color: palette.porcelain.opacity(porcelainMid * 0.22), location: 0.76),
                .init(color: palette.porcelain.opacity(0.0), location: 0.96),
                .init(color: palette.porcelain.opacity(0.0), location: 1.0)
            ])
            layer.fill(
                Path(CGRect(x: -1, y: -1, width: 2, height: 2)),
                with: .radialGradient(
                    grad,
                    center: .zero,
                    startRadius: 0,
                    endRadius: 0.90
                )
            )
        }

        // Extra serene sky-luminescence when spotless
        if isSpotless {
            ctx.drawLayer { layer in
                layer.translateBy(x: 146, y: 66)
                layer.scaleBy(x: 82, y: 46)
                let skyHalo = Gradient(stops: [
                    .init(color: palette.porcelain.opacity(isDark ? 0.14 : 0.13), location: 0.0),
                    .init(color: palette.frost.opacity(isDark ? 0.07 : 0.14), location: 0.40),
                    .init(color: palette.porcelain.opacity(isDark ? 0.03 : 0.03), location: 0.76),
                    .init(color: palette.porcelain.opacity(0.0), location: 0.96),
                    .init(color: palette.porcelain.opacity(0.0), location: 1.0)
                ])
                layer.fill(
                    Path(CGRect(x: -1, y: -1, width: 2, height: 2)),
                    with: .radialGradient(
                        skyHalo,
                        center: .zero,
                        startRadius: 0,
                        endRadius: 0.90
                    )
                )
            }
        }
    }

    private static let sweep = SumiBrushGeometry.curve([
        (43, 111), (69, 132), (111, 105), (137, 83),
        (163, 61), (193, 39), (235, 43)
    ], width: 6.1, pressed: true)

    private static let distant = SumiBrushGeometry.curve([
        (4, 92), (50, 87), (72, 55), (122, 69),
        (172, 83), (215, 79), (270, 53)
    ], width: 26)
    private static let near = SumiBrushGeometry.curve([
        (10, 122), (61, 132), (96, 96), (145, 98),
        (194, 100), (212, 125), (276, 80)
    ], width: 31)

    private func drawMist(in ctx: inout GraphicsContext, palette: ZenArtPalette, time: TimeInterval?) {
        let sway = CGFloat(sin((time ?? 0) * 0.95))
        ctx.translateBy(x: 4 * sway, y: 2 * sway)
        Self.distant.wash(in: &ctx, color: palette.mistSoft.opacity(0.13))
        ctx.translateBy(x: -7 * sway, y: -4 * sway)
        Self.near.wash(in: &ctx, color: (phase == .spotless ? palette.celadon : palette.mist).opacity(0.115))
    }

    private func drawWind(in ctx: inout GraphicsContext, palette: ZenArtPalette,
                          time: TimeInterval?, brightened: Bool) {
        let breath = sin((time ?? 0) * 1.42)
        ctx.translateBy(x: CGFloat(1.5 * breath), y: CGFloat(-2.2 * breath))
        Self.sweep.paint(in: &ctx, palette: palette, hairs: 4,
                         strength: brightened ? 0.98 : 0.9 + 0.05 * breath)
        guard phase != .spotless else { return }

        let flecks: [(CGFloat, CGFloat, CGFloat, Double)] = [
            (78, 101, 1.7, 0.36), (91, 95, 1.1, 0.28), (150, 89, 1.6, 0.46),
            (188, 38, 2.4, 0.67), (196, 33, 1.3, 0.38), (223, 55, 1.8, 0.43)
        ]
        for (i, fleck) in flecks.enumerated() {
            let (x, y, r, opacity) = fleck
            let drift = time.map { CGFloat(sin($0 * 0.92 + Double(i) * 1.1)) } ?? 0
            var dab = ctx
            dab.translateBy(x: x + 4 * drift, y: y - 2.5 * drift)
            dab.scaleBy(x: r, y: r)
            dab.rotate(by: .degrees(Double(i % 3) * 17 - 16))
            var drop = Path()
            drop.move(to: CGPoint(x: 1.52, y: -0.86))
            drop.addCurve(to: CGPoint(x: -0.65, y: 0.56),
                          control1: CGPoint(x: 0.38, y: -0.68), control2: CGPoint(x: -1.14, y: -0.48))
            drop.addQuadCurve(to: CGPoint(x: 1.52, y: -0.86), control: CGPoint(x: 0.04, y: 1.17))
            dab.fill(drop, with: .color(palette.ink.opacity(opacity)))
        }
    }
}

// MARK: - 静 · 墨圆映水

@MainActor
struct SingingBowlUninstallHeroView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let hasTrashedAlert: Bool
    private let isLoading: Bool
    @State private var loadingStartDate = Date()
    private let onTapRing: (() -> Void)?

    @State private var ringStartDate: Date?
    @State private var ringStopTask: Task<Void, Never>?
    @State private var hovered = false

    private static let ringDuration: TimeInterval = 1.5

    init(hasTrashedAlert: Bool, isLoading: Bool = false, onTapRing: (() -> Void)? = nil) {
        self.hasTrashedAlert = hasTrashedAlert
        self.isLoading = isLoading
        self.onTapRing = onTapRing
    }

    var body: some View {
        let palette = ZenArtPalette.resolve(scheme)

        Group {
            if isLoading && !reduceMotion {
                TimelineView(.animation) { timeline in
                    let elapsed = max(0, timeline.date.timeIntervalSince(loadingStartDate))
                    waterMoonComposition(
                        palette: palette,
                        ringElapsed: elapsed.truncatingRemainder(dividingBy: Self.ringDuration)
                    )
                }
            } else if let startDate = ringStartDate, !reduceMotion {
                TimelineView(.animation) { timeline in
                    let elapsed = max(0, timeline.date.timeIntervalSince(startDate))
                    waterMoonComposition(palette: palette, ringElapsed: elapsed)
                }
            } else {
                waterMoonComposition(palette: palette, ringElapsed: nil)
            }
        }
        .frame(width: 280, height: 168)
        .offset(y: hovered && !reduceMotion ? -1.5 : 0)
        .animation(
            reduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24),
            value: hovered
        )
        .contentShape(Rectangle())
        .onHover { isInside in
            hovered = isInside
        }
        .onTapGesture {
            triggerRing()
        }
        .onDisappear {
            ringStopTask?.cancel()
            ringStopTask = nil
            ringStartDate = nil
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("静 · 水月归空")
        .accessibilityAddTraits(.isButton)
    }

    private func triggerRing() {
        onTapRing?()
        guard !reduceMotion else { return }

        ringStopTask?.cancel()
        ringStartDate = Date()
        ringStopTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(Int(Self.ringDuration * 1000)))
            } catch {
                return
            }
            ringStartDate = nil
            ringStopTask = nil
        }
    }

    private var waterPlaneFadeMask: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.0),
                .init(color: .clear, location: 0.06),
                .init(color: .white.opacity(0.88), location: 0.24),
                .init(color: .white, location: 0.50),
                .init(color: .white.opacity(0.88), location: 0.76),
                .init(color: .clear, location: 0.94),
                .init(color: .clear, location: 1.0)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    @ViewBuilder
    private func waterMoonComposition(
        palette: ZenArtPalette,
        ringElapsed: TimeInterval?
    ) -> some View {
        ZStack {
            Canvas { ctx, _ in
                drawAmbientMoonMist(in: &ctx, palette: palette, ringElapsed: ringElapsed)
            }

            Canvas { ctx, _ in
                drawWaterReflectionPlane(in: &ctx, palette: palette, ringElapsed: ringElapsed)
            }
            .mask(waterPlaneFadeMask)

            Canvas { ctx, _ in
                drawWaterMoonHalo(in: &ctx, palette: palette, ringElapsed: ringElapsed)
            }
        }
    }

    private func ringPulseFactor(ringElapsed: TimeInterval?) -> Double {
        guard let elapsed = ringElapsed, elapsed >= 0, elapsed <= Self.ringDuration else {
            return 0.0
        }
        let p = elapsed / Self.ringDuration
        return sin(p * .pi) * exp(-1.6 * p)
    }

    private func drawAmbientMoonMist(
        in ctx: inout GraphicsContext,
        palette: ZenArtPalette,
        ringElapsed: TimeInterval?
    ) {
        let isDark = scheme == .dark
        let pulse = ringPulseFactor(ringElapsed: ringElapsed)

        ctx.drawLayer { layer in
            layer.translateBy(x: 138, y: 78)
            layer.scaleBy(x: 98, y: 62)
            let frostAlpha = (isDark ? 0.06 : 0.15) + 0.04 * pulse
            let porcelainAlpha = (isDark ? 0.10 : 0.10) + 0.06 * pulse
            let grad = Gradient(stops: [
                .init(color: palette.frost.opacity(frostAlpha), location: 0.0),
                .init(color: palette.porcelain.opacity(porcelainAlpha), location: 0.42),
                .init(color: palette.porcelain.opacity(porcelainAlpha * 0.22), location: 0.76),
                .init(color: palette.porcelain.opacity(0.0), location: 0.96),
                .init(color: palette.porcelain.opacity(0.0), location: 1.0)
            ])
            layer.fill(
                Path(CGRect(x: -1, y: -1, width: 2, height: 2)),
                with: .radialGradient(
                    grad,
                    center: .zero,
                    startRadius: 0,
                    endRadius: 0.90
                )
            )
        }
    }

    private static let enso = SumiBrushGeometry.arc(
        center: CGPoint(x: 140, y: 68), rx: 33, ry: 32.6,
        from: 219, to: 8, width: 7.1, pressed: true
    )

    private func drawWaterMoonHalo(
        in ctx: inout GraphicsContext, palette: ZenArtPalette, ringElapsed: TimeInterval?
    ) {
        let pulse = ringPulseFactor(ringElapsed: ringElapsed)
        let strength = hovered && !reduceMotion ? 0.96 : 0.9
        Self.enso.paint(in: &ctx, palette: palette, hairs: 3, strength: strength + 0.07 * pulse)
        if hasTrashedAlert {
            var seal = Path()
            seal.move(to: CGPoint(x: 161, y: 42))
            seal.addCurve(to: CGPoint(x: 163, y: 47),
                          control1: CGPoint(x: 164.5, y: 41), control2: CGPoint(x: 166, y: 46))
            seal.addCurve(to: CGPoint(x: 161, y: 42),
                          control1: CGPoint(x: 159, y: 48), control2: CGPoint(x: 158, y: 43))
            ctx.drawLayer { layer in
                layer.addFilter(.blur(radius: 2))
                layer.fill(seal, with: .color(palette.amberStar.opacity(0.45)))
            }
            ctx.fill(seal, with: .color(palette.amberStar.opacity(0.94)))
        }
    }

    private func drawWaterReflectionPlane(
        in ctx: inout GraphicsContext, palette: ZenArtPalette, ringElapsed: TimeInterval?
    ) {
        let pulse = ringPulseFactor(ringElapsed: ringElapsed)
        SumiBrushGeometry.curve([(36, 129), (106, 115), (158, 139), (242, 124)], width: 19)
            .wash(in: &ctx, color: palette.celadon.opacity(0.12 + pulse * 0.05))

        let reflections: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (136, 113, 19, 2.9), (143, 119, 14, 2.3), (135, 125, 10, 1.9), (141, 133, 7, 1.5)
        ]
        for (i, reflection) in reflections.enumerated() {
            let (center, y, span, width) = reflection
            let sway = sin((ringElapsed ?? 0) * 9 + Double(i)) * pulse
            let x = center + CGFloat(sway * 6)
            let color = i == 1 ? palette.celadon : palette.mist
            SumiBrushGeometry.curve([
                (x - span, y), (x - span * 0.3, y - 1.8), (x + span * 0.6, y + 1.5), (x + span, y - 0.7)
            ], width: width).wisp(in: &ctx, color: color.opacity(0.49 - 0.085 * Double(i)))
        }

        let rings: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (123, 50, 7, 162, 6), (126, 82, 12, 201, 31), (128, 114, 17, 135, -18)
        ]
        for (i, ring) in rings.enumerated() {
            let (y, rx, ry, start, end) = ring
            SumiBrushGeometry.arc(center: CGPoint(x: 140, y: y), rx: rx, ry: ry,
                                  from: start, to: end, width: 1.85 - CGFloat(i) * 0.32)
                .wisp(in: &ctx, color: palette.mist.opacity(0.34 - 0.075 * Double(i)))
        }
        guard let elapsed = ringElapsed else { return }
        for i in 0..<3 {
            let t = (elapsed - 0.17 * Double(i)) / 1.16
            guard t > 0 && t < 1 else { continue }
            let radius = CGFloat(22 + 99 * (1 - pow(1 - t, 2)))
            let fade = sin(.pi * t) * (1 - t)
            let angle = CGFloat(i) * 13
            let color = i == 1 ? palette.mist : palette.celadon
            SumiBrushGeometry.arc(center: CGPoint(x: 140, y: 126), rx: radius, ry: radius * 0.17,
                                  from: 212 - angle, to: -10 - angle, width: 2.2 - CGFloat(t))
                .wisp(in: &ctx, color: color.opacity(0.68 * fade))
        }
    }
}

// MARK: - Uninstall App Ripple Anatomy Diagram ('器 · 痕 · 私')

@MainActor
struct AppRippleAnatomyDiagram: View {
    @Environment(\.colorScheme) private var scheme

    private let appIcon: NSImage?
    private let fallbackTitle: String
    private let hasApp: Bool
    private let hasCache: Bool
    private let hasPersonal: Bool
    private let isTrashed: Bool

    init(
        appIcon: NSImage?,
        fallbackTitle: String,
        hasApp: Bool,
        hasCache: Bool,
        hasPersonal: Bool,
        isTrashed: Bool
    ) {
        self.appIcon = appIcon
        self.fallbackTitle = fallbackTitle
        self.hasApp = hasApp
        self.hasCache = hasCache
        self.hasPersonal = hasPersonal
        self.isTrashed = isTrashed
    }

    private var appDimmed: Bool {
        !hasApp || isTrashed
    }

    private var fallbackGlyph: String {
        let trimmed = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "A" }
        return String(first).uppercased()
    }

    var body: some View {
        let palette = ZenArtPalette.resolve(scheme)

        ZStack(alignment: .topLeading) {
            // Concentric 3-ring anatomy canvas
            Canvas { ctx, _ in
                let center = CGPoint(x: 72, y: 52)
                let inactiveHairline = palette.mist.opacity(scheme == .dark ? 0.18 : 0.22)

                // Outer dashed ring: 私 (个人数据)
                if hasPersonal {
                    let personalGlow = Gradient(stops: [
                        .init(color: palette.personalStroke.opacity(0.0), location: 0.68),
                        .init(color: palette.personalStroke.opacity(0.10), location: 0.92),
                        .init(color: palette.personalStroke.opacity(0.0), location: 1.0)
                    ])
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: center.x - 46, y: center.y - 46, width: 92, height: 92)),
                        with: .radialGradient(personalGlow, center: center, startRadius: 0, endRadius: 46)
                    )
                }
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: center.x - 44, y: center.y - 44, width: 88, height: 88)),
                    with: .color(
                        hasPersonal
                            ? palette.personalStroke.opacity(0.76)
                            : inactiveHairline
                    ),
                    style: StrokeStyle(lineWidth: hasPersonal ? 1.15 : 0.75, dash: [4, 3.5])
                )

                // Middle solid ring: 痕 (缓存与容器)
                if hasCache {
                    let cacheGlow = Gradient(stops: [
                        .init(color: palette.cacheStroke.opacity(0.0), location: 0.48),
                        .init(color: palette.cacheStroke.opacity(0.13), location: 0.86),
                        .init(color: palette.cacheStroke.opacity(0.0), location: 1.0)
                    ])
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: center.x - 33, y: center.y - 33, width: 66, height: 66)),
                        with: .radialGradient(cacheGlow, center: center, startRadius: 0, endRadius: 33)
                    )
                }
                SumiBrushGeometry.arc(center: center, rx: 30.5, ry: 30.5,
                                      from: 312, to: -48, width: hasCache ? 2.0 : 1.15)
                    .wisp(in: &ctx, color: hasCache ? palette.cacheStroke.opacity(0.88) : inactiveHairline,
                          echo: false)

                // Dashed outer frame when app bundle is missing or trashed
                if appDimmed {
                    let dashedFrame = Path(
                        roundedRect: CGRect(x: 53.5, y: 33.5, width: 37, height: 37),
                        cornerRadius: 9.5,
                        style: .continuous
                    )
                    ctx.stroke(
                        dashedFrame,
                        with: .color(palette.mist.opacity(0.28)),
                        style: StrokeStyle(lineWidth: 1.0, dash: [3.5, 2.5])
                    )
                }
            }

            // Center 36x36 rounded app tile: 器 (本体)
            appTile
                .frame(width: 36, height: 36)
                .position(x: 72, y: 52)

            // Crisp right-side Zen taxonomy legend (器 / 痕 / 私)
            legendRow(
                label: "器",
                dotColor: appDimmed ? palette.hairlineStrong : JingTheme.inkSecondary(scheme),
                dotOpacity: appDimmed ? 0.45 : 0.82,
                textColor: JingTheme.inkSecondary(scheme),
                textOpacity: appDimmed ? 0.45 : 0.88
            )
            .position(x: 136, y: 26)

            legendRow(
                label: "痕",
                dotColor: hasCache ? palette.cacheStroke : palette.hairlineStrong,
                dotOpacity: hasCache ? 1.0 : 0.42,
                textColor: hasCache ? palette.cacheText : JingTheme.inkTertiary(scheme),
                textOpacity: hasCache ? 1.0 : 0.52
            )
            .position(x: 136, y: 52)

            legendRow(
                label: "私",
                dotColor: hasPersonal ? palette.personalStroke : palette.hairlineStrong,
                dotOpacity: hasPersonal ? 1.0 : 0.42,
                textColor: hasPersonal ? palette.personalText : JingTheme.inkTertiary(scheme),
                textOpacity: hasPersonal ? 1.0 : 0.52
            )
            .position(x: 136, y: 78)
        }
        .frame(width: 156, height: 104)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("器与痕结构图")
    }

    @ViewBuilder
    private var appTile: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Group {
            if let appIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 36, height: 36)
                    .clipShape(shape)
            } else {
                ZStack {
                    shape.fill(
                        LinearGradient(
                            colors: [
                                Color(.sRGB, red: 0.36, green: 0.55, blue: 0.55),
                                Color(.sRGB, red: 0.19, green: 0.32, blue: 0.39)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    Text(fallbackGlyph)
                        .font(.system(size: 15, weight: .medium, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
        }
        .overlay(
            shape.strokeBorder(Color.white.opacity(0.32), lineWidth: 1)
        )
        .saturation(appDimmed ? 0.12 : 1.0)
        .opacity(appDimmed ? 0.40 : 1.0)
    }

    private func legendRow(
        label: String,
        dotColor: Color,
        dotOpacity: Double,
        textColor: Color,
        textOpacity: Double
    ) -> some View {
        HStack(spacing: 4.5) {
            Circle()
                .fill(dotColor.opacity(dotOpacity))
                .frame(width: 4.4, height: 4.4)
            Text(label)
                .font(.system(size: 9.5, weight: .regular))
                .foregroundStyle(textColor.opacity(textOpacity))
        }
        .frame(width: 26, alignment: .leading)
    }
}

// MARK: - Delicate Sidebar Glass Etching

@MainActor
struct SidebarZenEtchingView: View {
    @Environment(\.colorScheme) private var scheme

    private let page: JingPage

    init(page: JingPage) {
        self.page = page
    }

    var body: some View {
        let palette = ZenArtPalette.resolve(scheme)

        Canvas { ctx, size in
            ctx.scaleBy(x: size.width / 112, y: size.height / 24)
            SumiBrushGeometry.etching(in: &ctx, page: page, palette: palette)
        }
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .white, location: 0.18),
                    .init(color: .white, location: 0.82),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
        .frame(width: 184, height: 44)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Calligraphic Brush 'Jing' Signature ('毛笔手写笔意')

@MainActor
struct CalligraphicJingSignatureView: View {
    @Environment(\.colorScheme) private var scheme

    private let page: JingPage
    private let compact: Bool

    init(page: JingPage, compact: Bool = false) {
        self.page = page
        self.compact = compact
    }

    var body: some View {
        let palette = ZenArtPalette.resolve(scheme)
        let ink = JingTheme.inkPrimary(scheme).opacity(scheme == .dark ? 0.68 : 0.66)

        Group {
            if compact {
                HStack(alignment: .center, spacing: 5) {
                    calligraphicWordmark(ink: ink)
                        .frame(width: 50, height: 20)

                    compactRippleTrail(palette: palette)
                        .frame(width: 36, height: 10)
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    calligraphicWordmark(ink: ink)
                        .frame(width: 64, height: 26)

                    sanctuaryEtching(palette: palette)
                        .frame(width: 112, height: 24)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Brush Wordmark ('Jing')

    private func calligraphicWordmark(ink: Color) -> some View {
        Canvas { ctx, size in
            // Design space: 124 x 50 (preserves natural ~2.48:1 calligraphy proportion)
            let sx = size.width / 124.0
            let sy = size.height / 50.0
            ctx.scaleBy(x: sx, y: sy)

            let primaryInk = GraphicsContext.Shading.color(ink)
            let dryInk = GraphicsContext.Shading.color(ink.opacity(0.76))

            // 1. 'J' — subtle calligraphic brush entry serif (斜顿起笔, short & right-anchored so it never reads as 'T')
            let jCap = Self.brushRibbon(
                start: CGPoint(x: 18.8, y: 10.6),
                startRadius: 1.35,
                segments: [
                    .init(
                        c1: CGPoint(x: 22.0, y: 9.4),
                        c2: CGPoint(x: 25.6, y: 8.6),
                        end: CGPoint(x: 28.4, y: 9.4),
                        midRadius: 1.95,
                        endRadius: 2.38
                    )
                ]
            )
            ctx.fill(jCap, with: primaryInk)

            // 2. 'J' — descending brush stem sweeping into unmistakable open 'J' hook (竖弯钩)
            let jStem = Self.brushRibbon(
                start: CGPoint(x: 26.8, y: 9.4),
                startRadius: 2.48,
                segments: [
                    .init(
                        c1: CGPoint(x: 25.8, y: 19.4),
                        c2: CGPoint(x: 24.4, y: 30.2),
                        end: CGPoint(x: 21.4, y: 38.4),
                        midRadius: 2.12,
                        endRadius: 2.04
                    ),
                    .init(
                        c1: CGPoint(x: 18.2, y: 45.8),
                        c2: CGPoint(x: 10.2, y: 47.6),
                        end: CGPoint(x: 5.4, y: 43.2),
                        midRadius: 2.28,
                        endRadius: 1.52
                    ),
                    .init(
                        c1: CGPoint(x: 2.8, y: 40.6),
                        c2: CGPoint(x: 3.6, y: 36.8),
                        end: CGPoint(x: 8.2, y: 34.4),
                        midRadius: 0.98,
                        endRadius: 0.44
                    )
                ]
            )
            ctx.fill(jStem, with: primaryInk)

            // 3. 'i' — spirited teardrop brush dot (顿点)
            var iDot = Path()
            iDot.move(to: CGPoint(x: 41.4, y: 10.8))
            iDot.addCurve(
                to: CGPoint(x: 46.6, y: 14.5),
                control1: CGPoint(x: 44.6, y: 11.2),
                control2: CGPoint(x: 47.2, y: 12.8)
            )
            iDot.addCurve(
                to: CGPoint(x: 43.2, y: 16.0),
                control1: CGPoint(x: 46.1, y: 15.9),
                control2: CGPoint(x: 44.5, y: 16.5)
            )
            iDot.addCurve(
                to: CGPoint(x: 41.4, y: 10.8),
                control1: CGPoint(x: 41.7, y: 15.4),
                control2: CGPoint(x: 41.0, y: 12.6)
            )
            iDot.closeSubpath()
            ctx.fill(iDot, with: primaryInk)

            // 4. 'i' — vertical brush stem with running-script upward flick (牵丝)
            let iStem = Self.brushRibbon(
                start: CGPoint(x: 42.0, y: 20.8),
                startRadius: 2.15,
                segments: [
                    .init(
                        c1: CGPoint(x: 41.4, y: 26.0),
                        c2: CGPoint(x: 40.6, y: 31.4),
                        end: CGPoint(x: 40.8, y: 35.0),
                        midRadius: 1.85,
                        endRadius: 2.08
                    ),
                    .init(
                        c1: CGPoint(x: 41.0, y: 37.0),
                        c2: CGPoint(x: 43.0, y: 37.2),
                        end: CGPoint(x: 46.6, y: 33.8),
                        midRadius: 1.45,
                        endRadius: 0.48
                    )
                ]
            )
            ctx.fill(iStem, with: primaryInk)

            // 5. 'n' — poised left leg
            let nLeft = Self.brushRibbon(
                start: CGPoint(x: 54.4, y: 20.8),
                startRadius: 2.22,
                segments: [
                    .init(
                        c1: CGPoint(x: 53.7, y: 25.8),
                        c2: CGPoint(x: 52.9, y: 31.2),
                        end: CGPoint(x: 52.0, y: 36.2),
                        midRadius: 1.82,
                        endRadius: 2.10
                    )
                ]
            )
            ctx.fill(nLeft, with: primaryInk)

            // 6. 'n' — fluid running-script arch & right leg with airy flick
            let nArch = Self.brushRibbon(
                start: CGPoint(x: 53.5, y: 27.0),
                startRadius: 0.72,
                segments: [
                    .init(
                        c1: CGPoint(x: 56.6, y: 22.4),
                        c2: CGPoint(x: 61.8, y: 19.4),
                        end: CGPoint(x: 66.4, y: 20.2),
                        midRadius: 1.28,
                        endRadius: 1.98
                    ),
                    .init(
                        c1: CGPoint(x: 69.8, y: 20.8),
                        c2: CGPoint(x: 71.6, y: 24.0),
                        end: CGPoint(x: 71.0, y: 29.8),
                        midRadius: 2.22,
                        endRadius: 1.96
                    ),
                    .init(
                        c1: CGPoint(x: 70.6, y: 33.6),
                        c2: CGPoint(x: 70.6, y: 36.4),
                        end: CGPoint(x: 72.6, y: 36.4),
                        midRadius: 2.05,
                        endRadius: 1.55
                    ),
                    .init(
                        c1: CGPoint(x: 74.2, y: 36.4),
                        c2: CGPoint(x: 75.8, y: 35.2),
                        end: CGPoint(x: 77.8, y: 33.3),
                        midRadius: 1.02,
                        endRadius: 0.45
                    )
                ]
            )
            ctx.fill(nArch, with: primaryInk)

            // 7. 'g' — expressive calligraphic oval bowl
            let gBowl = Self.brushRibbon(
                start: CGPoint(x: 101.8, y: 22.2),
                startRadius: 1.38,
                segments: [
                    .init(
                        c1: CGPoint(x: 99.0, y: 19.6),
                        c2: CGPoint(x: 93.6, y: 19.2),
                        end: CGPoint(x: 89.6, y: 21.6),
                        midRadius: 1.12,
                        endRadius: 1.62
                    ),
                    .init(
                        c1: CGPoint(x: 85.6, y: 24.0),
                        c2: CGPoint(x: 84.2, y: 29.2),
                        end: CGPoint(x: 86.2, y: 33.0),
                        midRadius: 2.28,
                        endRadius: 2.08
                    ),
                    .init(
                        c1: CGPoint(x: 87.8, y: 36.0),
                        c2: CGPoint(x: 92.4, y: 36.8),
                        end: CGPoint(x: 96.2, y: 34.4),
                        midRadius: 1.68,
                        endRadius: 1.18
                    ),
                    .init(
                        c1: CGPoint(x: 99.2, y: 32.5),
                        c2: CGPoint(x: 101.2, y: 29.4),
                        end: CGPoint(x: 102.4, y: 25.4),
                        midRadius: 0.92,
                        endRadius: 0.65
                    )
                ]
            )
            ctx.fill(gBowl, with: primaryInk)

            // 8. 'g' — descender stem, graceful brush loop & tapered ink hook
            let gDescender = Self.brushRibbon(
                start: CGPoint(x: 104.2, y: 20.2),
                startRadius: 2.32,
                segments: [
                    .init(
                        c1: CGPoint(x: 103.6, y: 26.4),
                        c2: CGPoint(x: 102.6, y: 34.0),
                        end: CGPoint(x: 100.6, y: 39.8),
                        midRadius: 2.05,
                        endRadius: 2.15
                    ),
                    .init(
                        c1: CGPoint(x: 98.6, y: 45.6),
                        c2: CGPoint(x: 93.0, y: 48.6),
                        end: CGPoint(x: 87.8, y: 46.8),
                        midRadius: 2.18,
                        endRadius: 1.56
                    ),
                    .init(
                        c1: CGPoint(x: 84.2, y: 45.6),
                        c2: CGPoint(x: 83.2, y: 42.4),
                        end: CGPoint(x: 86.0, y: 40.4),
                        midRadius: 1.16,
                        endRadius: 0.96
                    )
                ]
            )
            ctx.fill(gDescender, with: primaryInk)

            // Delicate flying-white tapered hook crossing out from the 'g' loop
            let gHook = Self.brushRibbon(
                start: CGPoint(x: 85.8, y: 40.5),
                startRadius: 0.94,
                segments: [
                    .init(
                        c1: CGPoint(x: 90.0, y: 37.8),
                        c2: CGPoint(x: 101.2, y: 37.6),
                        end: CGPoint(x: 113.8, y: 34.8),
                        midRadius: 0.72,
                        endRadius: 0.34
                    )
                ]
            )
            ctx.fill(gHook, with: dryInk)
        }
    }

    // MARK: Compact 112x24 Sanctuary Zen Etching

    private func sanctuaryEtching(palette: ZenArtPalette) -> some View {
        Canvas { ctx, size in
            let sx = size.width / 112.0
            let sy = size.height / 24.0
            ctx.scaleBy(x: sx, y: sy)

            SumiBrushGeometry.etching(in: &ctx, page: page, palette: palette)
        }
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.22), location: 0.0),
                    .init(color: .white, location: 0.14),
                    .init(color: .white, location: 0.76),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
    }

    // MARK: Whisper-Subtle 36x10 Compact Ripple Trail

    private func compactRippleTrail(palette: ZenArtPalette) -> some View {
        Canvas { ctx, size in
            let sx = size.width / 36.0
            let sy = size.height / 10.0
            ctx.scaleBy(x: sx, y: sy)

            SumiBrushGeometry.etching(in: &ctx, page: page, palette: palette, compact: true)
        }
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.85), location: 0.0),
                    .init(color: .white, location: 0.35),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
    }

    // MARK: Variable-Width Brush Geometry Helpers

    private struct BrushSegment {
        let c1: CGPoint
        let c2: CGPoint
        let end: CGPoint
        let midRadius: CGFloat
        let endRadius: CGFloat
    }

    private static func brushRibbon(
        start: CGPoint,
        startRadius: CGFloat,
        segments: [BrushSegment],
        nibAngle: CGFloat = -0.66,
        stepsPerSegment: Int = 22
    ) -> Path {
        guard !segments.isEmpty else { return Path() }

        struct Sample {
            let point: CGPoint
            let tangent: CGPoint
            let normal: CGPoint
            let radius: CGFloat
        }

        let nibX = cos(nibAngle)
        let nibY = sin(nibAngle)

        var samples: [Sample] = []
        samples.reserveCapacity(segments.count * stepsPerSegment + 1)

        var currentStart = start
        var currentRadius = startRadius
        var lastTangent = CGPoint(x: 1, y: 0)

        for (segIndex, seg) in segments.enumerated() {
            let firstStep = segIndex == 0 ? 0 : 1
            for step in firstStep...stepsPerSegment {
                let t = CGFloat(step) / CGFloat(stepsPerSegment)
                let u = 1.0 - t

                let x = u * u * u * currentStart.x
                    + 3.0 * u * u * t * seg.c1.x
                    + 3.0 * u * t * t * seg.c2.x
                    + t * t * t * seg.end.x
                let y = u * u * u * currentStart.y
                    + 3.0 * u * u * t * seg.c1.y
                    + 3.0 * u * t * t * seg.c2.y
                    + t * t * t * seg.end.y

                let dx = 3.0 * u * u * (seg.c1.x - currentStart.x)
                    + 6.0 * u * t * (seg.c2.x - seg.c1.x)
                    + 3.0 * t * t * (seg.end.x - seg.c2.x)
                let dy = 3.0 * u * u * (seg.c1.y - currentStart.y)
                    + 6.0 * u * t * (seg.c2.y - seg.c1.y)
                    + 3.0 * t * t * (seg.end.y - seg.c2.y)

                let len = hypot(dx, dy)
                let tangent: CGPoint
                if len > 1e-4 {
                    tangent = CGPoint(x: dx / len, y: dy / len)
                    lastTangent = tangent
                } else {
                    let fx = seg.end.x - currentStart.x
                    let fy = seg.end.y - currentStart.y
                    let flen = hypot(fx, fy)
                    tangent = flen > 1e-4 ? CGPoint(x: fx / flen, y: fy / flen) : lastTangent
                }

                let normal = CGPoint(x: -tangent.y, y: tangent.x)
                let baseRadius = u * u * currentRadius + 2.0 * u * t * seg.midRadius + t * t * seg.endRadius
                let nibMod = 0.80 + 0.20 * abs(tangent.x * nibY - tangent.y * nibX)
                let effectiveRadius = max(0.25, baseRadius * nibMod)

                samples.append(
                    Sample(
                        point: CGPoint(x: x, y: y),
                        tangent: tangent,
                        normal: normal,
                        radius: effectiveRadius
                    )
                )
            }
            currentStart = seg.end
            currentRadius = seg.endRadius
        }

        guard let first = samples.first, let last = samples.last else { return Path() }

        var path = Path()
        let firstLeft = CGPoint(
            x: first.point.x + first.normal.x * first.radius,
            y: first.point.y + first.normal.y * first.radius
        )
        path.move(to: firstLeft)

        for sample in samples.dropFirst() {
            path.addLine(
                to: CGPoint(
                    x: sample.point.x + sample.normal.x * sample.radius,
                    y: sample.point.y + sample.normal.y * sample.radius
                )
            )
        }

        // Rounded brush end cap
        for step in 1...5 {
            let phi = (CGFloat(step) / 6.0) * .pi
            let c = cos(phi)
            let s = sin(phi)
            path.addLine(
                to: CGPoint(
                    x: last.point.x + (c * last.normal.x + s * last.tangent.x) * last.radius,
                    y: last.point.y + (c * last.normal.y + s * last.tangent.y) * last.radius
                )
            )
        }

        for sample in samples.reversed() {
            path.addLine(
                to: CGPoint(
                    x: sample.point.x - sample.normal.x * sample.radius,
                    y: sample.point.y - sample.normal.y * sample.radius
                )
            )
        }

        // Rounded brush start cap
        for step in 1...5 {
            let phi = (CGFloat(step) / 6.0) * .pi
            let c = cos(phi)
            let s = sin(phi)
            path.addLine(
                to: CGPoint(
                    x: first.point.x + (-c * first.normal.x - s * first.tangent.x) * first.radius,
                    y: first.point.y + (-c * first.normal.y - s * first.tangent.y) * first.radius
                )
            )
        }

        path.closeSubpath()
        return path
    }
}
