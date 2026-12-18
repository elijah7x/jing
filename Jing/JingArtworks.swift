import AppKit
import SwiftUI

// MARK: - Shared Ethereal Artwork Palette (Mist-Gray + Oort Clear-Sky Azure)

private struct ZenArtPalette {
    let mist: Color
    let mistSoft: Color
    let frost: Color
    let azure: Color
    let azureGlow: Color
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
                mist: srgb(186, 200, 216),
                mistSoft: srgb(170, 186, 204),
                frost: .white,
                azure: srgb(110, 180, 250),
                azureGlow: srgb(142, 204, 255),
                amberStar: srgb(242, 190, 108),
                cacheStroke: srgb(110, 180, 250),
                cacheText: srgb(138, 198, 252),
                personalStroke: srgb(228, 178, 100),
                personalText: srgb(238, 196, 128),
                hairline: srgb(186, 200, 216, 0.20),
                hairlineStrong: srgb(186, 200, 216, 0.30),
                etch: srgb(186, 200, 216),
                etchOpacity: 0.16
            )
        }

        return ZenArtPalette(
            mist: srgb(112, 126, 142),
            mistSoft: srgb(128, 142, 158),
            frost: .white,
            azure: srgb(68, 144, 232),
            azureGlow: srgb(104, 174, 248),
            amberStar: srgb(224, 164, 78),
            cacheStroke: srgb(68, 144, 232),
            cacheText: srgb(56, 126, 206),
            personalStroke: srgb(206, 150, 68),
            personalText: srgb(164, 114, 44),
            hairline: srgb(138, 150, 164, 0.22),
            hairlineStrong: srgb(138, 150, 164, 0.30),
            etch: srgb(138, 150, 164),
            etchOpacity: 0.20
        )
    }
}

// MARK: - Ethereal Tapered Ribbon Geometry Helpers

private enum ZenRibbonGeometry {
    static func cubicRibbon(
        points: [(p0: CGPoint, c1: CGPoint, c2: CGPoint, p1: CGPoint)],
        stepsPerSegment: Int = 32,
        widthAt: (CGFloat) -> CGFloat
    ) -> Path {
        guard !points.isEmpty else { return Path() }

        struct Sample {
            let point: CGPoint
            let normal: CGPoint
            let halfWidth: CGFloat
        }

        let totalSteps = points.count * stepsPerSegment
        var samples: [Sample] = []
        samples.reserveCapacity(totalSteps + 1)

        var lastTangent = CGPoint(x: 1, y: 0)

        for (segIndex, seg) in points.enumerated() {
            let firstStep = segIndex == 0 ? 0 : 1
            for step in firstStep...stepsPerSegment {
                let t = CGFloat(step) / CGFloat(stepsPerSegment)
                let u = 1.0 - t

                let x = u * u * u * seg.p0.x
                    + 3.0 * u * u * t * seg.c1.x
                    + 3.0 * u * t * t * seg.c2.x
                    + t * t * t * seg.p1.x
                let y = u * u * u * seg.p0.y
                    + 3.0 * u * u * t * seg.c1.y
                    + 3.0 * u * t * t * seg.c2.y
                    + t * t * t * seg.p1.y

                let dx = 3.0 * u * u * (seg.c1.x - seg.p0.x)
                    + 6.0 * u * t * (seg.c2.x - seg.c1.x)
                    + 3.0 * t * t * (seg.p1.x - seg.c2.x)
                let dy = 3.0 * u * u * (seg.c1.y - seg.p0.y)
                    + 6.0 * u * t * (seg.c2.y - seg.c1.y)
                    + 3.0 * t * t * (seg.p1.y - seg.c2.y)

                let len = hypot(dx, dy)
                let tangent: CGPoint
                if len > 1e-4 {
                    tangent = CGPoint(x: dx / len, y: dy / len)
                    lastTangent = tangent
                } else {
                    tangent = lastTangent
                }

                let globalT = CGFloat(segIndex * stepsPerSegment + step) / CGFloat(totalSteps)
                let halfW = max(0.05, widthAt(globalT) * 0.5)
                samples.append(
                    Sample(
                        point: CGPoint(x: x, y: y),
                        normal: CGPoint(x: -tangent.y, y: tangent.x),
                        halfWidth: halfW
                    )
                )
            }
        }

        guard let first = samples.first else { return Path() }

        var path = Path()
        path.move(
            to: CGPoint(
                x: first.point.x + first.normal.x * first.halfWidth,
                y: first.point.y + first.normal.y * first.halfWidth
            )
        )
        for sample in samples.dropFirst() {
            path.addLine(
                to: CGPoint(
                    x: sample.point.x + sample.normal.x * sample.halfWidth,
                    y: sample.point.y + sample.normal.y * sample.halfWidth
                )
            )
        }
        for sample in samples.reversed() {
            path.addLine(
                to: CGPoint(
                    x: sample.point.x - sample.normal.x * sample.halfWidth,
                    y: sample.point.y - sample.normal.y * sample.halfWidth
                )
            )
        }
        path.closeSubpath()
        return path
    }

    static func arcRibbon(
        center: CGPoint,
        radius: CGFloat,
        startDegrees: CGFloat,
        endDegrees: CGFloat,
        steps: Int = 72,
        widthAt: (CGFloat) -> CGFloat
    ) -> Path {
        struct Sample {
            let point: CGPoint
            let radial: CGPoint
            let halfWidth: CGFloat
        }

        var samples: [Sample] = []
        samples.reserveCapacity(steps + 1)

        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let deg = startDegrees + (endDegrees - startDegrees) * t
            let rad = deg * .pi / 180.0
            let c = cos(rad)
            let s = sin(rad)
            let pt = CGPoint(x: center.x + radius * c, y: center.y + radius * s)
            let halfW = max(0.05, widthAt(t) * 0.5)
            samples.append(Sample(point: pt, radial: CGPoint(x: c, y: s), halfWidth: halfW))
        }

        guard let first = samples.first else { return Path() }

        var path = Path()
        path.move(
            to: CGPoint(
                x: first.point.x + first.radial.x * first.halfWidth,
                y: first.point.y + first.radial.y * first.halfWidth
            )
        )
        for sample in samples.dropFirst() {
            path.addLine(
                to: CGPoint(
                    x: sample.point.x + sample.radial.x * sample.halfWidth,
                    y: sample.point.y + sample.radial.y * sample.halfWidth
                )
            )
        }
        for sample in samples.reversed() {
            path.addLine(
                to: CGPoint(
                    x: sample.point.x - sample.radial.x * sample.halfWidth,
                    y: sample.point.y - sample.radial.y * sample.halfWidth
                )
            )
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Clean Hero ('净 · 流岚拂净' / Ethereal Wind-Mist Veil)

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
            // 1. Soft diffused ambient breath halo (frost + whisper brand-azure glow)
            Canvas { ctx, _ in
                drawAmbientBreathHalo(in: &ctx, palette: palette, time: time)
            }

            // 2. Three layered gossamer mist-gray silk veils + four ultra-fine dry-mist filaments
            Canvas { ctx, _ in
                drawMistVeilsAndFilaments(in: &ctx, palette: palette, time: time)
            }
            .mask(horizontalDissolveMask)

            // 3. One weightless Oort Clear-Sky Azure wind-breath light ribbon + dissolving mist motes
            Canvas { ctx, _ in
                drawAzureWindBreath(
                    in: &ctx,
                    palette: palette,
                    time: time,
                    brightened: idleHoverActive
                )
                if phase != .spotless {
                    drawMistMotes(in: &ctx, palette: palette, time: time)
                }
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
            let azureMid = (isSpotless ? (isDark ? 0.14 : 0.14) : (isDark ? 0.09 : 0.10)) * breath
            let grad = Gradient(stops: [
                .init(color: palette.frost.opacity(frostCore), location: 0.0),
                .init(color: palette.azureGlow.opacity(azureMid), location: 0.42),
                .init(color: palette.azureGlow.opacity(azureMid * 0.22), location: 0.76),
                .init(color: palette.azureGlow.opacity(0.0), location: 0.96),
                .init(color: palette.azureGlow.opacity(0.0), location: 1.0)
            ])
            layer.fill(
                Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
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
                    .init(color: palette.azureGlow.opacity(isDark ? 0.14 : 0.13), location: 0.0),
                    .init(color: palette.frost.opacity(isDark ? 0.07 : 0.14), location: 0.40),
                    .init(color: palette.azureGlow.opacity(isDark ? 0.03 : 0.03), location: 0.76),
                    .init(color: palette.azureGlow.opacity(0.0), location: 0.96),
                    .init(color: palette.azureGlow.opacity(0.0), location: 1.0)
                ])
                layer.fill(
                    Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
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

    private func drawMistVeilsAndFilaments(
        in ctx: inout GraphicsContext,
        palette: ZenArtPalette,
        time: TimeInterval?
    ) {
        let isDark = scheme == .dark
        let t = (phase == .scanning && time != nil) ? time! : 0.0
        let sway1 = phase == .scanning ? CGFloat(sin(t * 1.25) * 3.2) : 0
        let sway2 = phase == .scanning ? CGFloat(sin(t * 1.25 + 1.45) * 2.8) : 0
        let sway3 = phase == .scanning ? CGFloat(sin(t * 1.25 + 2.75) * 2.6) : 0
        let driftX = phase == .scanning ? CGFloat(sin(t * 0.95) * 5.0) : 0

        // Veil 1: Upper gossamer frost-mist ribbon (y ~ 62..96)
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 2.6))
            let veil1 = mistBandPath(
                top: (
                    CGPoint(x: 4 + driftX * 0.5, y: 78 + sway1 * 0.4),
                    CGPoint(x: 68 + driftX, y: 61 - sway1),
                    CGPoint(x: 146 + driftX, y: 65 + sway1 * 0.6),
                    CGPoint(x: 196 + driftX * 0.7, y: 72 - sway1 * 0.4),
                    CGPoint(x: 232 + driftX * 0.5, y: 77 - sway1 * 0.6),
                    CGPoint(x: 256, y: 68 + sway1 * 0.3),
                    CGPoint(x: 276, y: 65)
                ),
                bottom: (
                    CGPoint(x: 4 + driftX * 0.5, y: 98 + sway1 * 0.3),
                    CGPoint(x: 76 + driftX, y: 84 - sway1 * 0.5),
                    CGPoint(x: 152 + driftX, y: 90 + sway1 * 0.4),
                    CGPoint(x: 198 + driftX * 0.7, y: 94),
                    CGPoint(x: 236, y: 97),
                    CGPoint(x: 258, y: 90),
                    CGPoint(x: 276, y: 87)
                )
            )
            let grad1 = Gradient(stops: [
                .init(color: palette.frost.opacity(isDark ? 0.11 : 0.36), location: 0.0),
                .init(color: palette.mist.opacity(isDark ? 0.12 : 0.15), location: 0.42),
                .init(color: palette.mist.opacity(0.0), location: 1.0)
            ])
            layer.fill(
                veil1,
                with: .linearGradient(
                    grad1,
                    startPoint: CGPoint(x: 92, y: 62),
                    endPoint: CGPoint(x: 132, y: 98)
                )
            )
        }

        // Veil 2: Mid translucent mist-gray silk wave (y ~ 78..116)
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 1.8))
            let veil2 = mistBandPath(
                top: (
                    CGPoint(x: 2 - driftX * 0.4, y: 94 - sway2 * 0.4),
                    CGPoint(x: 56 - driftX * 0.6, y: 82 + sway2),
                    CGPoint(x: 126 - driftX * 0.5, y: 80 - sway2 * 0.7),
                    CGPoint(x: 174, y: 90 + sway2 * 0.5),
                    CGPoint(x: 214, y: 98 + sway2 * 0.6),
                    CGPoint(x: 248, y: 86 - sway2 * 0.4),
                    CGPoint(x: 278, y: 84)
                ),
                bottom: (
                    CGPoint(x: 2 - driftX * 0.4, y: 116),
                    CGPoint(x: 62, y: 108 + sway2 * 0.4),
                    CGPoint(x: 132, y: 106 - sway2 * 0.3),
                    CGPoint(x: 180, y: 114),
                    CGPoint(x: 222, y: 118),
                    CGPoint(x: 252, y: 110),
                    CGPoint(x: 278, y: 108)
                )
            )
            let grad2 = Gradient(stops: [
                .init(color: palette.mist.opacity(isDark ? 0.16 : 0.21), location: 0.0),
                .init(color: palette.mistSoft.opacity(isDark ? 0.07 : 0.10), location: 0.55),
                .init(color: palette.mistSoft.opacity(0.0), location: 1.0)
            ])
            layer.fill(
                veil2,
                with: .linearGradient(
                    grad2,
                    startPoint: CGPoint(x: 120, y: 80),
                    endPoint: CGPoint(x: 158, y: 118)
                )
            )
        }

        // Veil 3: Foreground frost-silk drift (y ~ 98..136)
        ctx.drawLayer { layer in
            layer.addFilter(.blur(radius: 1.2))
            let veil3 = mistBandPath(
                top: (
                    CGPoint(x: 6 + driftX * 0.6, y: 114 + sway3 * 0.4),
                    CGPoint(x: 64 + driftX * 0.8, y: 103 - sway3 * 0.8),
                    CGPoint(x: 138 + driftX * 0.6, y: 100 + sway3 * 0.6),
                    CGPoint(x: 186, y: 109 - sway3 * 0.5),
                    CGPoint(x: 222, y: 116 - sway3 * 0.4),
                    CGPoint(x: 252, y: 110 + sway3 * 0.3),
                    CGPoint(x: 274, y: 107)
                ),
                bottom: (
                    CGPoint(x: 6 + driftX * 0.6, y: 136),
                    CGPoint(x: 72, y: 128),
                    CGPoint(x: 146, y: 126),
                    CGPoint(x: 192, y: 134),
                    CGPoint(x: 228, y: 138),
                    CGPoint(x: 256, y: 132),
                    CGPoint(x: 274, y: 130)
                )
            )
            let grad3 = Gradient(stops: [
                .init(color: palette.frost.opacity(isDark ? 0.13 : 0.44), location: 0.0),
                .init(color: palette.mist.opacity(isDark ? 0.12 : 0.16), location: 0.46),
                .init(color: palette.mist.opacity(0.0), location: 1.0)
            ])
            layer.fill(
                veil3,
                with: .linearGradient(
                    grad3,
                    startPoint: CGPoint(x: 134, y: 100),
                    endPoint: CGPoint(x: 152, y: 137)
                )
            )
        }

        // Four ultra-fine dry-mist contour filaments (0.55..0.75pt)
        let filaments: [(path: Path, width: CGFloat, alpha: Double)] = [
            (
                cubicCurve(
                    CGPoint(x: 18, y: 76 + sway1 * 0.3),
                    CGPoint(x: 78, y: 63 - sway1 * 0.7),
                    CGPoint(x: 148, y: 67 + sway1 * 0.5),
                    CGPoint(x: 198, y: 73 - sway1 * 0.3),
                    CGPoint(x: 228, y: 76),
                    CGPoint(x: 248, y: 70),
                    CGPoint(x: 266, y: 68)
                ),
                0.55,
                isDark ? 0.13 : 0.17
            ),
            (
                cubicCurve(
                    CGPoint(x: 12, y: 92 - sway2 * 0.3),
                    CGPoint(x: 68, y: 81 + sway2 * 0.8),
                    CGPoint(x: 132, y: 82 - sway2 * 0.5),
                    CGPoint(x: 180, y: 91 + sway2 * 0.4),
                    CGPoint(x: 214, y: 97),
                    CGPoint(x: 244, y: 88),
                    CGPoint(x: 268, y: 86)
                ),
                0.72,
                isDark ? 0.19 : 0.25
            ),
            (
                cubicCurve(
                    CGPoint(x: 14, y: 112 + sway3 * 0.3),
                    CGPoint(x: 72, y: 102 - sway3 * 0.6),
                    CGPoint(x: 140, y: 101 + sway3 * 0.5),
                    CGPoint(x: 188, y: 110 - sway3 * 0.3),
                    CGPoint(x: 220, y: 116),
                    CGPoint(x: 246, y: 111),
                    CGPoint(x: 264, y: 109)
                ),
                0.65,
                isDark ? 0.16 : 0.22
            ),
            (
                cubicCurve(
                    CGPoint(x: 28, y: 128 - sway1 * 0.2),
                    CGPoint(x: 92, y: 122 + sway2 * 0.3),
                    CGPoint(x: 152, y: 124 - sway3 * 0.3),
                    CGPoint(x: 204, y: 129),
                    CGPoint(x: 228, y: 131),
                    CGPoint(x: 244, y: 127),
                    CGPoint(x: 258, y: 125)
                ),
                0.58,
                isDark ? 0.12 : 0.16
            )
        ]

        for filament in filaments {
            ctx.stroke(
                filament.path,
                with: .color(palette.mist.opacity(filament.alpha)),
                style: StrokeStyle(lineWidth: filament.width, lineCap: .round)
            )
        }
    }

    private func drawAzureWindBreath(
        in ctx: inout GraphicsContext,
        palette: ZenArtPalette,
        time: TimeInterval?,
        brightened: Bool
    ) {
        let isDark = scheme == .dark
        let t = (phase == .scanning && time != nil) ? time! : 0.0
        let lift = phase == .scanning ? CGFloat(sin(t * 1.75) * 2.4) : 0
        let crestShift = phase == .scanning ? CGFloat(cos(t * 1.45) * 2.0) : 0
        let scanPulse = phase == .scanning ? (0.90 + 0.16 * (0.5 + 0.5 * sin(t * 2.1))) : 1.0

        let p0 = CGPoint(x: 34, y: 114 + lift * 0.4)
        let c1 = CGPoint(x: 86, y: 124 - lift * 0.5)
        let c2 = CGPoint(x: 116, y: 98 + crestShift * 0.6)
        let p1 = CGPoint(x: 148, y: 84 - lift * 0.7)
        let c3 = CGPoint(x: 180, y: 70 - crestShift * 0.7)
        let c4 = CGPoint(x: 208, y: 56 + lift * 0.4)
        let p2 = CGPoint(x: 244, y: 58 - lift * 0.3)

        let segments: [(p0: CGPoint, c1: CGPoint, c2: CGPoint, p1: CGPoint)] = [
            (p0, c1, c2, p1),
            (p1, c3, c4, p2)
        ]

        // A. Soft blurred Oort Clear-Sky Azure aura
        let auraAlpha = (brightened ? 0.23 : 0.16) * scanPulse
        ctx.drawLayer { auraLayer in
            auraLayer.addFilter(.blur(radius: 6.0))
            let centerline = cubicCurve(p0, c1, c2, p1, c3, c4, p2)
            let auraGrad = Gradient(stops: [
                .init(color: palette.azureGlow.opacity(0.0), location: 0.0),
                .init(color: palette.azureGlow.opacity(auraAlpha * 0.72), location: 0.24),
                .init(color: palette.azure.opacity(auraAlpha), location: 0.52),
                .init(color: palette.azureGlow.opacity(auraAlpha * 0.80), location: 0.78),
                .init(color: palette.azureGlow.opacity(0.0), location: 1.0)
            ])
            auraLayer.stroke(
                centerline,
                with: .linearGradient(auraGrad, startPoint: p0, endPoint: p2),
                style: StrokeStyle(lineWidth: 6.2, lineCap: .round)
            )
        }

        // B. Variable-width tapered calligraphic light ribbon (0.2pt -> 1.55pt -> 0.15pt)
        let ribbonPath = ZenRibbonGeometry.cubicRibbon(points: segments, stepsPerSegment: 36) { u in
            // Smooth asymmetric taper peaking at u = 0.46 (1.55pt)
            let peak: CGFloat = 0.46
            if u <= peak {
                let s = Double(u / peak)
                let eased = max(0.0, sin(s * .pi * 0.5))
                return 0.20 + (1.55 - 0.20) * CGFloat(pow(eased, 1.35))
            } else {
                let s = Double((u - peak) / (1.0 - peak))
                let eased = max(0.0, cos(s * .pi * 0.5))
                return 0.15 + (1.55 - 0.15) * CGFloat(pow(eased, 1.45))
            }
        }

        let peakAzureOpacity = min(0.86, (brightened ? 0.80 : 0.68) * scanPulse)
        let ribbonGrad = Gradient(stops: [
            .init(color: palette.mistSoft.opacity(0.0), location: 0.0),
            .init(color: palette.mistSoft.opacity(isDark ? 0.34 : 0.42), location: 0.16),
            .init(color: palette.azure.opacity(peakAzureOpacity), location: 0.48),
            .init(color: palette.azureGlow.opacity(peakAzureOpacity * 0.88), location: 0.72),
            .init(color: palette.frost.opacity(isDark ? 0.34 : 0.54), location: 0.90),
            .init(color: palette.frost.opacity(0.0), location: 1.0)
        ])
        ctx.fill(
            ribbonPath,
            with: .linearGradient(ribbonGrad, startPoint: p0, endPoint: p2)
        )

        // C. Delicate frost-white core sheen hugging the S-curve crest
        var crestLine = Path()
        crestLine.move(to: CGPoint(x: 96, y: 111))
        crestLine.addCurve(
            to: CGPoint(x: 148, y: 84 - lift * 0.7),
            control1: CGPoint(x: 114, y: 103 + crestShift * 0.4),
            control2: CGPoint(x: 132, y: 91 - lift * 0.4)
        )
        crestLine.addCurve(
            to: CGPoint(x: 204, y: 61),
            control1: CGPoint(x: 164, y: 77 - crestShift * 0.5),
            control2: CGPoint(x: 184, y: 66 + lift * 0.2)
        )
        let sheenGrad = Gradient(stops: [
            .init(color: palette.frost.opacity(0.0), location: 0.0),
            .init(color: palette.frost.opacity(isDark ? 0.30 : 0.48), location: 0.5),
            .init(color: palette.frost.opacity(0.0), location: 1.0)
        ])
        ctx.stroke(
            crestLine,
            with: .linearGradient(sheenGrad, startPoint: CGPoint(x: 96, y: 111), endPoint: CGPoint(x: 204, y: 61)),
            style: StrokeStyle(lineWidth: 0.45, lineCap: .round)
        )

        // D. Whisper-delicate secondary companion wind-silk filament flowing ~9pt below/beside
        let sp0 = CGPoint(x: 42, y: 123 + lift * 0.3)
        let sc1 = CGPoint(x: 92, y: 132 - lift * 0.4)
        let sc2 = CGPoint(x: 123, y: 107 + crestShift * 0.5)
        let sp1 = CGPoint(x: 155, y: 93 - lift * 0.6)
        let sc3 = CGPoint(x: 187, y: 79 - crestShift * 0.6)
        let sc4 = CGPoint(x: 214, y: 65 + lift * 0.3)
        let sp2 = CGPoint(x: 242, y: 67 - lift * 0.2)

        let companionSilk = cubicCurve(sp0, sc1, sc2, sp1, sc3, sc4, sp2)
        let companionAzure = (brightened ? 0.28 : 0.22) * scanPulse
        let companionGrad = Gradient(stops: [
            .init(color: palette.mist.opacity(0.0), location: 0.0),
            .init(color: palette.mistSoft.opacity(isDark ? 0.16 : 0.20), location: 0.22),
            .init(color: palette.azureGlow.opacity(companionAzure), location: 0.54),
            .init(color: palette.mistSoft.opacity(isDark ? 0.12 : 0.15), location: 0.82),
            .init(color: palette.mist.opacity(0.0), location: 1.0)
        ])
        ctx.stroke(
            companionSilk,
            with: .linearGradient(companionGrad, startPoint: sp0, endPoint: sp2),
            style: StrokeStyle(lineWidth: 0.45, lineCap: .round)
        )
    }

    private func drawMistMotes(
        in ctx: inout GraphicsContext,
        palette: ZenArtPalette,
        time: TimeInterval?
    ) {
        let isDark = scheme == .dark
        let motes: [(x: CGFloat, y: CGFloat, r: CGFloat, isAzure: Bool, alpha: Double, phaseOffset: Double)] = [
            (204, 64, 0.85, false, isDark ? 0.28 : 0.34, 0.0),
            (221, 52, 1.20, true, isDark ? 0.76 : 0.68, 0.45),
            (236, 61, 0.75, false, isDark ? 0.22 : 0.28, 0.90),
            (248, 45, 1.05, false, isDark ? 0.20 : 0.25, 1.35),
            (258, 55, 0.70, false, isDark ? 0.16 : 0.20, 1.80)
        ]

        for mote in motes {
            var dx: CGFloat = 0
            var dy: CGFloat = 0
            var fade = 1.0

            if let time, phase == .scanning {
                let cycle = ((time + mote.phaseOffset).truncatingRemainder(dividingBy: 2.6) + 2.6)
                    .truncatingRemainder(dividingBy: 2.6) / 2.6
                let eased = 0.5 - 0.5 * cos(cycle * .pi * 2.0)
                dx = CGFloat(6.5 * eased)
                dy = CGFloat(-2.2 * eased)
                fade = 0.42 + 0.58 * sin(cycle * .pi)
            }

            let cx = mote.x + dx
            let cy = mote.y + dy

            if mote.isAzure {
                ctx.drawLayer { glow in
                    glow.addFilter(.blur(radius: 2.4))
                    let haloR = mote.r * 3.1
                    glow.fill(
                        Path(ellipseIn: CGRect(x: cx - haloR, y: cy - haloR, width: haloR * 2, height: haloR * 2)),
                        with: .color(palette.azureGlow.opacity(0.30 * fade))
                    )
                }
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - mote.r, y: cy - mote.r, width: mote.r * 2, height: mote.r * 2)),
                    with: .color(palette.azure.opacity(mote.alpha * fade))
                )
            } else {
                ctx.fill(
                    Path(ellipseIn: CGRect(x: cx - mote.r, y: cy - mote.r, width: mote.r * 2, height: mote.r * 2)),
                    with: .color(palette.mist.opacity(mote.alpha * fade))
                )
            }
        }
    }

    private func mistBandPath(
        top: (CGPoint, CGPoint, CGPoint, CGPoint, CGPoint, CGPoint, CGPoint),
        bottom: (CGPoint, CGPoint, CGPoint, CGPoint, CGPoint, CGPoint, CGPoint)
    ) -> Path {
        var path = Path()
        path.move(to: top.0)
        path.addCurve(to: top.3, control1: top.1, control2: top.2)
        path.addCurve(to: top.6, control1: top.4, control2: top.5)
        path.addLine(to: bottom.6)
        path.addCurve(to: bottom.3, control1: bottom.5, control2: bottom.4)
        path.addCurve(to: bottom.0, control1: bottom.2, control2: bottom.1)
        path.closeSubpath()
        return path
    }

    private func cubicCurve(
        _ p0: CGPoint,
        _ c1: CGPoint,
        _ c2: CGPoint,
        _ p1: CGPoint,
        _ c3: CGPoint,
        _ c4: CGPoint,
        _ p2: CGPoint
    ) -> Path {
        var path = Path()
        path.move(to: p0)
        path.addCurve(to: p1, control1: c1, control2: c2)
        path.addCurve(to: p2, control1: c3, control2: c4)
        return path
    }
}

// MARK: - Uninstall Hero ('静 · 水月归空' / Dissolving Water-Moon Halo)

@MainActor
struct SingingBowlUninstallHeroView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let hasTrashedAlert: Bool
    private let onTapRing: (() -> Void)?

    @State private var ringStartDate: Date?
    @State private var ringStopTask: Task<Void, Never>?
    @State private var hovered = false

    private static let ringDuration: TimeInterval = 1.5

    init(hasTrashedAlert: Bool, onTapRing: (() -> Void)? = nil) {
        self.hasTrashedAlert = hasTrashedAlert
        self.onTapRing = onTapRing
    }

    var body: some View {
        let palette = ZenArtPalette.resolve(scheme)

        Group {
            if let startDate = ringStartDate, !reduceMotion {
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
            // 1. Soft atmospheric ambient mist glow
            Canvas { ctx, _ in
                drawAmbientMoonMist(in: &ctx, palette: palette, ringElapsed: ringElapsed)
            }

            // 2. Lower perspective mist-water reflection arcs + vertical brand-azure shimmer + tap ripples
            Canvas { ctx, _ in
                drawWaterReflectionPlane(in: &ctx, palette: palette, ringElapsed: ringElapsed)
            }
            .mask(waterPlaneFadeMask)

            // 3. Upper-center half-dissolving vertical Water-Moon Enso halo + azure crescent focal accent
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
            let azureAlpha = (isDark ? 0.10 : 0.10) + 0.06 * pulse
            let grad = Gradient(stops: [
                .init(color: palette.frost.opacity(frostAlpha), location: 0.0),
                .init(color: palette.azureGlow.opacity(azureAlpha), location: 0.42),
                .init(color: palette.azureGlow.opacity(azureAlpha * 0.22), location: 0.76),
                .init(color: palette.azureGlow.opacity(0.0), location: 0.96),
                .init(color: palette.azureGlow.opacity(0.0), location: 1.0)
            ])
            layer.fill(
                Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                with: .radialGradient(
                    grad,
                    center: .zero,
                    startRadius: 0,
                    endRadius: 0.90
                )
            )
        }
    }

    private func drawWaterMoonHalo(
        in ctx: inout GraphicsContext,
        palette: ZenArtPalette,
        ringElapsed: TimeInterval?
    ) {
        let isDark = scheme == .dark
        let center = CGPoint(x: 140, y: 72)
        let radius: CGFloat = 33.0
        let pulse = ringPulseFactor(ringElapsed: ringElapsed)
        let hoverBoost = (hovered && !reduceMotion) ? 1.12 : 1.0

        // Lower-left 215-degree arc: 242 deg (upper-left) down through 180/135/90 to 27 deg (lower-right),
        // leaving the upper-right 145 degrees completely dissolved into open empty air ('虚幻消融留白').
        let startDeg: CGFloat = 242.0
        let endDeg: CGFloat = 27.0

        // A. Blurred soft mist-gray crescent wash
        ctx.drawLayer { wash in
            wash.addFilter(.blur(radius: 5.5))
            let washPath = ZenRibbonGeometry.arcRibbon(
                center: center,
                radius: radius,
                startDegrees: startDeg,
                endDegrees: endDeg,
                steps: 64
            ) { t in
                let belly = max(0.0, sin(Double(t) * .pi))
                return 0.4 + 4.8 * CGFloat(pow(belly, 1.3))
            }
            let washGrad = Gradient(stops: [
                .init(color: palette.mist.opacity(0.0), location: 0.0),
                .init(color: palette.mist.opacity(isDark ? 0.15 : 0.18), location: 0.46),
                .init(color: palette.frost.opacity(isDark ? 0.10 : 0.28), location: 0.82),
                .init(color: palette.frost.opacity(0.0), location: 1.0)
            ])
            wash.fill(
                washPath,
                with: .linearGradient(
                    washGrad,
                    startPoint: CGPoint(x: 112, y: 46),
                    endPoint: CGPoint(x: 170, y: 96)
                )
            )
        }

        // B. Gossamer frost-white inner mist veil
        ctx.drawLayer { frostLayer in
            frostLayer.addFilter(.blur(radius: 1.8))
            let frostPath = ZenRibbonGeometry.arcRibbon(
                center: center,
                radius: radius - 0.6,
                startDegrees: startDeg - 4,
                endDegrees: endDeg + 6,
                steps: 64
            ) { t in
                let belly = max(0.0, sin(Double(t) * .pi))
                return 0.25 + 2.6 * CGFloat(pow(belly, 1.4))
            }
            let frostGrad = Gradient(stops: [
                .init(color: palette.frost.opacity(0.0), location: 0.0),
                .init(color: palette.frost.opacity(isDark ? 0.16 : 0.45), location: 0.48),
                .init(color: palette.frost.opacity(0.0), location: 1.0)
            ])
            frostLayer.fill(
                frostPath,
                with: .linearGradient(
                    frostGrad,
                    startPoint: CGPoint(x: 118, y: 44),
                    endPoint: CGPoint(x: 168, y: 92)
                )
            )
        }

        // C. Variable-width pale mist-gray & frost-white silk Enso arc (0.3pt -> 2.1pt -> 0.2pt)
        let ensoPath = ZenRibbonGeometry.arcRibbon(
            center: center,
            radius: radius,
            startDegrees: startDeg,
            endDegrees: endDeg,
            steps: 76
        ) { t in
            let peak: CGFloat = 0.46
            if t <= peak {
                let s = Double(t / peak)
                return 0.30 + (2.10 - 0.30) * CGFloat(pow(max(0.0, sin(s * .pi * 0.5)), 1.35))
            } else {
                let s = Double((t - peak) / (1.0 - peak))
                return 0.20 + (2.10 - 0.20) * CGFloat(pow(max(0.0, cos(s * .pi * 0.5)), 1.45))
            }
        }
        let ensoGrad = Gradient(stops: [
            .init(color: palette.frost.opacity(0.0), location: 0.0),
            .init(color: palette.mist.opacity(isDark ? 0.16 : 0.25), location: 0.20),
            .init(color: palette.mist.opacity(isDark ? 0.24 : 0.34), location: 0.50),
            .init(color: palette.frost.opacity(isDark ? 0.18 : 0.44), location: 0.80),
            .init(color: palette.frost.opacity(0.0), location: 1.0)
        ])
        ctx.fill(
            ensoPath,
            with: .linearGradient(
                ensoGrad,
                startPoint: CGPoint(x: 124, y: 43),
                endPoint: CGPoint(x: 170, y: 88)
            )
        )

        // D. Whisper dry-mist trailing wisps fading into empty air at both tips
        let upperWisp = arcStrokePath(center: center, radius: radius, startDegrees: 256, endDegrees: 238, steps: 14)
        ctx.stroke(
            upperWisp,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: palette.mist.opacity(0.0), location: 0.0),
                    .init(color: palette.mist.opacity(isDark ? 0.10 : 0.12), location: 1.0)
                ]),
                startPoint: CGPoint(x: 132, y: 39),
                endPoint: CGPoint(x: 123, y: 44)
            ),
            style: StrokeStyle(lineWidth: 0.45, lineCap: .round)
        )

        let lowerWisp = arcStrokePath(center: center, radius: radius, startDegrees: 30, endDegrees: 10, steps: 14)
        ctx.stroke(
            lowerWisp,
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: palette.mist.opacity(isDark ? 0.10 : 0.12), location: 0.0),
                    .init(color: palette.mist.opacity(0.0), location: 1.0)
                ]),
                startPoint: CGPoint(x: 168, y: 88),
                endPoint: CGPoint(x: 173, y: 78)
            ),
            style: StrokeStyle(lineWidth: 0.45, lineCap: .round)
        )

        // E. Quiet Oort Clear-Sky Azure focal accent: diffused dew-glow + delicate crescent filament
        let dewOpacity = min(0.28, (0.18 + 0.08 * pulse) * hoverBoost)
        ctx.drawLayer { dew in
            dew.translateBy(x: 135, y: 97)
            dew.scaleBy(x: 34, y: 26)
            let dewGrad = Gradient(stops: [
                .init(color: palette.azureGlow.opacity(dewOpacity), location: 0.0),
                .init(color: palette.azure.opacity(dewOpacity * 0.42), location: 0.44),
                .init(color: palette.azure.opacity(dewOpacity * 0.10), location: 0.76),
                .init(color: palette.azureGlow.opacity(0.0), location: 0.96),
                .init(color: palette.azureGlow.opacity(0.0), location: 1.0)
            ])
            dew.fill(
                Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                with: .radialGradient(dewGrad, center: .zero, startRadius: 0, endRadius: 0.90)
            )
        }

        // Soft blurred aura hugging the azure crescent
        ctx.drawLayer { crescentAura in
            crescentAura.addFilter(.blur(radius: 3.2))
            let auraArc = arcStrokePath(center: center, radius: radius - 1.3, startDegrees: 152, endDegrees: 48, steps: 32)
            let auraGrad = Gradient(stops: [
                .init(color: palette.azureGlow.opacity(0.0), location: 0.0),
                .init(color: palette.azureGlow.opacity(min(0.32, (0.20 + 0.10 * pulse) * hoverBoost)), location: 0.5),
                .init(color: palette.azureGlow.opacity(0.0), location: 1.0)
            ])
            crescentAura.stroke(
                auraArc,
                with: .linearGradient(
                    auraGrad,
                    startPoint: CGPoint(x: 110, y: 86),
                    endPoint: CGPoint(x: 162, y: 95)
                ),
                style: StrokeStyle(lineWidth: 3.4, lineCap: .round)
            )
        }

        // Crisp delicate Oort Clear-Sky Azure crescent filament (opacity 0.72 fading smoothly into mist-gray)
        let crescentPath = ZenRibbonGeometry.arcRibbon(
            center: center,
            radius: radius - 1.4,
            startDegrees: 158,
            endDegrees: 44,
            steps: 52
        ) { t in
            let curve = max(0.0, sin(Double(t) * .pi))
            return 0.15 + 1.32 * CGFloat(pow(curve, 1.35))
        }
        let crescentPeakOpacity = min(0.84, (0.72 + 0.10 * pulse) * hoverBoost)
        let crescentGrad = Gradient(stops: [
            .init(color: palette.mist.opacity(0.0), location: 0.0),
            .init(color: palette.mistSoft.opacity(isDark ? 0.24 : 0.30), location: 0.16),
            .init(color: palette.azure.opacity(crescentPeakOpacity), location: 0.50),
            .init(color: palette.azureGlow.opacity(crescentPeakOpacity * 0.86), location: 0.76),
            .init(color: palette.mistSoft.opacity(0.0), location: 1.0)
        ])
        ctx.fill(
            crescentPath,
            with: .linearGradient(
                crescentGrad,
                startPoint: CGPoint(x: 110, y: 84),
                endPoint: CGPoint(x: 164, y: 95)
            )
        )

        // F. Optional tiny 1.8pt warm amber starlight mote ONLY when trashed app remnants are present
        if hasTrashedAlert {
            let starCenter = CGPoint(x: 171.5, y: 87.5)
            ctx.drawLayer { starHalo in
                starHalo.addFilter(.blur(radius: 3.0))
                starHalo.fill(
                    Path(ellipseIn: CGRect(x: starCenter.x - 4.2, y: starCenter.y - 4.2, width: 8.4, height: 8.4)),
                    with: .color(palette.amberStar.opacity(isDark ? 0.34 : 0.28))
                )
            }
            ctx.fill(
                Path(ellipseIn: CGRect(x: starCenter.x - 0.9, y: starCenter.y - 0.9, width: 1.8, height: 1.8)),
                with: .color(palette.amberStar.opacity(0.88))
            )
        }
    }

    private func drawWaterReflectionPlane(
        in ctx: inout GraphicsContext,
        palette: ZenArtPalette,
        ringElapsed: TimeInterval?
    ) {
        let isDark = scheme == .dark
        let pulse = ringPulseFactor(ringElapsed: ringElapsed)

        // Soft mist-water sheen plane
        ctx.drawLayer { sheen in
            sheen.addFilter(.blur(radius: 4.5))
            sheen.translateBy(x: 140, y: 129)
            sheen.scaleBy(x: 94, y: 14)
            let sheenGrad = Gradient(stops: [
                .init(color: palette.frost.opacity(isDark ? 0.05 : 0.16), location: 0.0),
                .init(color: palette.mist.opacity(isDark ? 0.04 : 0.07), location: 0.48),
                .init(color: palette.mist.opacity(0.0), location: 0.96),
                .init(color: palette.mist.opacity(0.0), location: 1.0)
            ])
            sheen.fill(
                Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                with: .radialGradient(sheenGrad, center: .zero, startRadius: 0, endRadius: 0.90)
            )
        }

        // Whisper-soft vertical brand-azure shimmer reflecting on the water plane (y ~ 114..144)
        ctx.drawLayer { shimmerWash in
            shimmerWash.addFilter(.blur(radius: 5.0))
            shimmerWash.translateBy(x: 138, y: 128)
            shimmerWash.scaleBy(x: 24, y: 15)
            let shimmerGrad = Gradient(stops: [
                .init(color: palette.azureGlow.opacity((isDark ? 0.15 : 0.13) + 0.07 * pulse), location: 0.0),
                .init(color: palette.azure.opacity((isDark ? 0.06 : 0.05) + 0.04 * pulse), location: 0.48),
                .init(color: palette.azureGlow.opacity(0.0), location: 0.96),
                .init(color: palette.azureGlow.opacity(0.0), location: 1.0)
            ])
            shimmerWash.fill(
                Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                with: .radialGradient(shimmerGrad, center: .zero, startRadius: 0, endRadius: 0.90)
            )
        }

        let shimmerBars: [(y: CGFloat, halfW: CGFloat, lineW: CGFloat, alpha: Double, swaySign: CGFloat)] = [
            (118.0, 14.0, 0.70, isDark ? 0.34 : 0.30, 1.0),
            (124.5, 11.0, 0.65, isDark ? 0.26 : 0.23, -1.0),
            (131.5, 8.0, 0.58, isDark ? 0.19 : 0.16, 1.0),
            (138.5, 5.2, 0.52, isDark ? 0.13 : 0.11, -1.0)
        ]
        for bar in shimmerBars {
            let sway: CGFloat
            if let elapsed = ringElapsed {
                sway = bar.swaySign * CGFloat(sin(elapsed * 8.5) * 2.2 * exp(-1.8 * elapsed))
            } else {
                sway = 0
            }
            let x0 = 138.0 - bar.halfW + sway
            let x1 = 138.0 + bar.halfW + sway
            var line = Path()
            line.move(to: CGPoint(x: x0, y: bar.y))
            line.addLine(to: CGPoint(x: x1, y: bar.y))
            let barGrad = Gradient(stops: [
                .init(color: palette.azureGlow.opacity(0.0), location: 0.0),
                .init(color: palette.azure.opacity(bar.alpha + 0.14 * pulse), location: 0.5),
                .init(color: palette.azureGlow.opacity(0.0), location: 1.0)
            ])
            ctx.stroke(
                line,
                with: .linearGradient(barGrad, startPoint: CGPoint(x: x0, y: bar.y), endPoint: CGPoint(x: x1, y: bar.y)),
                style: StrokeStyle(lineWidth: bar.lineW, lineCap: .round)
            )
        }

        // 3 ultra-fine, wide perspective mist-water reflection ellipses (0.55..0.7pt, opacity 0.09..0.20)
        let reflectionRings: [(cy: CGFloat, rx: CGFloat, ry: CGFloat, width: CGFloat, alpha: Double)] = [
            (123.5, 66, 8.5, 0.70, isDark ? 0.17 : 0.20),
            (129.0, 94, 12.5, 0.62, isDark ? 0.13 : 0.14),
            (134.0, 122, 16.5, 0.55, isDark ? 0.09 : 0.09)
        ]
        for ring in reflectionRings {
            ctx.stroke(
                Path(ellipseIn: CGRect(x: 140 - ring.rx, y: ring.cy - ring.ry, width: ring.rx * 2, height: ring.ry * 2)),
                with: .color(palette.mist.opacity(ring.alpha)),
                lineWidth: ring.width
            )
        }

        // Finite 1.5s outward dissolving translucent azure + mist-gray water ripple animation on tap
        if let elapsed = ringElapsed {
            let waves: [(delay: TimeInterval, duration: TimeInterval, width: CGFloat, isAzure: Bool)] = [
                (0.00, 1.14, 1.05, true),
                (0.18, 1.18, 0.82, false),
                (0.34, 1.16, 0.68, true)
            ]
            for wave in waves {
                let local = elapsed - wave.delay
                guard local >= 0 && local <= wave.duration else { continue }
                let t = local / wave.duration
                let eased = 1.0 - pow(1.0 - t, 3.0) // cubic easeOut
                let scale = CGFloat(0.76 + (1.92 - 0.76) * eased)
                let rx = 58.0 * scale
                let ry = 8.2 * scale
                let rect = CGRect(x: 140 - rx, y: 127 - ry, width: rx * 2, height: ry * 2)
                let fade = 1.0 - eased

                if wave.isAzure {
                    ctx.drawLayer { glow in
                        glow.addFilter(.blur(radius: 2.2))
                        glow.stroke(
                            Path(ellipseIn: rect),
                            with: .color(palette.azureGlow.opacity(0.20 * fade)),
                            lineWidth: wave.width * 2.2
                        )
                    }
                    ctx.stroke(
                        Path(ellipseIn: rect),
                        with: .color(palette.azure.opacity(0.42 * fade)),
                        lineWidth: wave.width
                    )
                } else {
                    ctx.stroke(
                        Path(ellipseIn: rect),
                        with: .color(palette.mist.opacity(0.34 * fade)),
                        lineWidth: wave.width
                    )
                }
            }
        }
    }

    private func arcStrokePath(
        center: CGPoint,
        radius: CGFloat,
        startDegrees: CGFloat,
        endDegrees: CGFloat,
        steps: Int
    ) -> Path {
        var path = Path()
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let rad = (startDegrees + (endDegrees - startDegrees) * t) * .pi / 180.0
            let pt = CGPoint(x: center.x + radius * cos(rad), y: center.y + radius * sin(rad))
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        return path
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

                // Middle solid ring: 痕 (缓存与容器) — Oort Clear-Sky Azure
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
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: center.x - 30.5, y: center.y - 30.5, width: 61, height: 61)),
                    with: .color(
                        hasCache
                            ? palette.cacheStroke.opacity(0.84)
                            : inactiveHairline
                    ),
                    lineWidth: hasCache ? 1.25 : 0.75
                )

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
                                Color(.sRGB, red: 120 / 255, green: 184 / 255, blue: 248 / 255),
                                Color(.sRGB, red: 68 / 255, green: 144 / 255, blue: 232 / 255)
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
            let sx = size.width / 188.0
            let sy = size.height / 48.0
            ctx.scaleBy(x: sx, y: sy)

            let style = StrokeStyle(lineWidth: 0.8, lineCap: .round)
            let baseColor = palette.etch

            switch page {
            case .clean:
                let curves: [(Path, Double)] = [
                    (etchCurve((6, 15), (42, 15), (58, 9), (94, 12), (130, 15), (150, 11), (182, 13)), 1.0),
                    (etchCurve((4, 22), (44, 22), (60, 15), (96, 19), (132, 23), (152, 18), (184, 20)), 1.0),
                    (etchCurve((4, 30), (42, 30), (62, 24), (98, 28), (134, 32), (154, 27), (184, 29)), 1.0),
                    (etchCurve((10, 38), (50, 38), (72, 34), (106, 36), (138, 38), (158, 35), (178, 36)), 0.68)
                ]
                for (path, op) in curves {
                    ctx.stroke(
                        path,
                        with: .color(baseColor.opacity(palette.etchOpacity * op)),
                        style: style
                    )
                }
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: 56 - 8, y: 21 - 2.8, width: 16, height: 5.6)),
                    with: .color(baseColor.opacity(palette.etchOpacity * 0.46)),
                    style: style
                )

            case .uninstall:
                let arcs: [(dx: CGFloat, rx: CGFloat, ry: CGFloat, op: Double)] = [
                    (36, 42, 20, 1.00),
                    (52, 58, 28, 0.78),
                    (68, 74, 36, 0.54),
                    (82, 88, 43, 0.32)
                ]
                for arc in arcs {
                    let path = upperEllipticalArc(
                        centerX: 94,
                        baselineY: 46,
                        halfSpan: arc.dx,
                        rx: arc.rx,
                        ry: arc.ry
                    )
                    ctx.stroke(
                        path,
                        with: .color(baseColor.opacity(palette.etchOpacity * arc.op)),
                        style: style
                    )
                }
            }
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

    private func etchCurve(
        _ p0: (CGFloat, CGFloat),
        _ c1: (CGFloat, CGFloat),
        _ c2: (CGFloat, CGFloat),
        _ p1: (CGFloat, CGFloat),
        _ c3: (CGFloat, CGFloat),
        _ c4: (CGFloat, CGFloat),
        _ p2: (CGFloat, CGFloat)
    ) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: p0.0, y: p0.1))
        path.addCurve(
            to: CGPoint(x: p1.0, y: p1.1),
            control1: CGPoint(x: c1.0, y: c1.1),
            control2: CGPoint(x: c2.0, y: c2.1)
        )
        path.addCurve(
            to: CGPoint(x: p2.0, y: p2.1),
            control1: CGPoint(x: c3.0, y: c3.1),
            control2: CGPoint(x: c4.0, y: c4.1)
        )
        return path
    }

    private func upperEllipticalArc(
        centerX: CGFloat,
        baselineY: CGFloat,
        halfSpan: CGFloat,
        rx: CGFloat,
        ry: CGFloat
    ) -> Path {
        let cosT = min(1.0, max(0.0, Double(halfSpan / rx)))
        let sinT = sqrt(max(0.0, 1.0 - cosT * cosT))
        let theta = acos(cosT)
        let cy = baselineY + ry * CGFloat(sinT)

        let startAngle = Double.pi + theta
        let endAngle = 2.0 * Double.pi - theta
        let steps = 36

        var path = Path()
        for i in 0...steps {
            let t = startAngle + (endAngle - startAngle) * (Double(i) / Double(steps))
            let x = centerX + rx * CGFloat(cos(t))
            let y = cy + ry * CGFloat(sin(t))
            let pt = CGPoint(x: x, y: y)
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        return path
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

            let style = StrokeStyle(lineWidth: 0.78, lineCap: .round)
            let baseColor = palette.etch

            switch page {
            case .clean:
                let curves: [(Path, Double, Bool)] = [
                    (Self.etchCurve((2, 6.2), (24, 6.2), (35, 2.8), (56, 4.8), (77, 6.8), (90, 4.2), (109, 5.4)), 0.92, false),
                    (Self.etchCurve((1, 12.2), (26, 12.2), (36, 8.2), (57, 10.6), (78, 13.0), (91, 9.8), (110, 11.2)), 1.00, true),
                    (Self.etchCurve((3, 18.4), (27, 18.4), (39, 15.2), (60, 17.2), (81, 19.2), (94, 16.4), (108, 17.6)), 0.68, false)
                ]
                for (path, op, isAzureWisp) in curves {
                    let strokeColor = isAzureWisp
                        ? palette.azure.opacity(0.18)
                        : baseColor.opacity(palette.etchOpacity * op)
                    ctx.stroke(
                        path,
                        with: .color(strokeColor),
                        style: style
                    )
                }
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: 34 - 5.2, y: 11.4 - 1.8, width: 10.4, height: 3.6)),
                    with: .color(baseColor.opacity(palette.etchOpacity * 0.50)),
                    style: style
                )

            case .uninstall:
                let arcs: [(dx: CGFloat, rx: CGFloat, ry: CGFloat, op: Double, isAzureWisp: Bool)] = [
                    (24, 28, 12.5, 1.00, true),
                    (36, 40, 18.0, 0.76, false),
                    (48, 52, 23.0, 0.48, false)
                ]
                for arc in arcs {
                    let path = Self.upperEllipticalArc(
                        centerX: 54,
                        baselineY: 22.8,
                        halfSpan: arc.dx,
                        rx: arc.rx,
                        ry: arc.ry
                    )
                    let strokeColor = arc.isAzureWisp
                        ? palette.azure.opacity(0.18)
                        : baseColor.opacity(palette.etchOpacity * arc.op)
                    ctx.stroke(
                        path,
                        with: .color(strokeColor),
                        style: style
                    )
                }
            }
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

            let color = palette.etch.opacity(palette.etchOpacity * 1.35)
            let style = StrokeStyle(lineWidth: 0.8, lineCap: .round)

            switch page {
            case .clean:
                var topWave = Path()
                topWave.move(to: CGPoint(x: 1, y: 3.8))
                topWave.addCurve(
                    to: CGPoint(x: 34, y: 3.4),
                    control1: CGPoint(x: 11, y: 1.6),
                    control2: CGPoint(x: 23, y: 5.8)
                )
                ctx.stroke(topWave, with: .color(color), style: style)

                var bottomWave = Path()
                bottomWave.move(to: CGPoint(x: 3, y: 7.4))
                bottomWave.addCurve(
                    to: CGPoint(x: 28, y: 7.0),
                    control1: CGPoint(x: 12, y: 5.6),
                    control2: CGPoint(x: 20, y: 8.8)
                )
                ctx.stroke(bottomWave, with: .color(color.opacity(0.68)), style: style)

            case .uninstall:
                var innerArc = Path()
                innerArc.move(to: CGPoint(x: 2, y: 7.6))
                innerArc.addQuadCurve(to: CGPoint(x: 24, y: 7.6), control: CGPoint(x: 13, y: 2.2))
                ctx.stroke(innerArc, with: .color(color), style: style)

                var outerArc = Path()
                outerArc.move(to: CGPoint(x: 6, y: 8.8))
                outerArc.addQuadCurve(to: CGPoint(x: 33, y: 8.8), control: CGPoint(x: 19.5, y: 3.6))
                ctx.stroke(outerArc, with: .color(color.opacity(0.62)), style: style)
            }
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

    private static func etchCurve(
        _ p0: (CGFloat, CGFloat),
        _ c1: (CGFloat, CGFloat),
        _ c2: (CGFloat, CGFloat),
        _ p1: (CGFloat, CGFloat),
        _ c3: (CGFloat, CGFloat),
        _ c4: (CGFloat, CGFloat),
        _ p2: (CGFloat, CGFloat)
    ) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: p0.0, y: p0.1))
        path.addCurve(
            to: CGPoint(x: p1.0, y: p1.1),
            control1: CGPoint(x: c1.0, y: c1.1),
            control2: CGPoint(x: c2.0, y: c2.1)
        )
        path.addCurve(
            to: CGPoint(x: p2.0, y: p2.1),
            control1: CGPoint(x: c3.0, y: c3.1),
            control2: CGPoint(x: c4.0, y: c4.1)
        )
        return path
    }

    private static func upperEllipticalArc(
        centerX: CGFloat,
        baselineY: CGFloat,
        halfSpan: CGFloat,
        rx: CGFloat,
        ry: CGFloat
    ) -> Path {
        let cosT = min(1.0, max(0.0, Double(halfSpan / rx)))
        let sinT = sqrt(max(0.0, 1.0 - cosT * cosT))
        let theta = acos(cosT)
        let cy = baselineY + ry * CGFloat(sinT)

        let startAngle = Double.pi + theta
        let endAngle = 2.0 * Double.pi - theta
        let steps = 32

        var path = Path()
        for i in 0...steps {
            let t = startAngle + (endAngle - startAngle) * (Double(i) / Double(steps))
            let x = centerX + rx * CGFloat(cos(t))
            let y = cy + ry * CGFloat(sin(t))
            let pt = CGPoint(x: x, y: y)
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        return path
    }
}
