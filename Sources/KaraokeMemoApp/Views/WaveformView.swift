import AppKit
import SwiftUI

private struct TrackpadScrollView: NSViewRepresentable {
    var onScrollDelta: (CGFloat) -> Void
    var onDragDelta: (CGFloat) -> Void

    func makeNSView(context: Context) -> ScrollCatchingNSView {
        let view = ScrollCatchingNSView()
        view.onScrollDelta = onScrollDelta
        view.onDragDelta = onDragDelta
        return view
    }

    func updateNSView(_ nsView: ScrollCatchingNSView, context: Context) {
        nsView.onScrollDelta = onScrollDelta
        nsView.onDragDelta = onDragDelta
    }

    final class ScrollCatchingNSView: NSView {
        var onScrollDelta: ((CGFloat) -> Void)?
        var onDragDelta: ((CGFloat) -> Void)?
        private var lastDragX: CGFloat = 0

        override var acceptsFirstResponder: Bool { true }
        override var isOpaque: Bool { false }

        override func scrollWheel(with event: NSEvent) {
            let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 10
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
            let delta = abs(dx) >= abs(dy) ? dx : dy
            if abs(delta) > 0.01 {
                onScrollDelta?(delta)
            } else {
                super.scrollWheel(with: event)
            }
        }

        override func mouseDown(with event: NSEvent) {
            lastDragX = convert(event.locationInWindow, from: nil).x
        }

        override func mouseDragged(with event: NSEvent) {
            let x = convert(event.locationInWindow, from: nil).x
            let dx = x - lastDragX
            lastDragX = x
            if abs(dx) > 0.1 {
                onDragDelta?(dx)
            }
        }
    }
}

struct ZoomedWaveformView: View {
    let levels: [Float]
    var sliceStartIndex: Int = 0
    let maxAmplitude: Float
    let duration: Double
    let currentTime: Double
    let isLive: Bool
    let isPaused: Bool
    var fixedBarsPerSecond: Double? = nil
    var onSeek: ((Double) -> Void)?
    var onSeekDelta: ((Double) -> Void)? = nil

    private let visibleSeconds: Double = 10.0
    private let rulerHeight: CGFloat = 24

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let totalH = geo.size.height
            let waveH = max(40, totalH - rulerHeight)
            let midY = waveH / 2
            let pixelsPerSecond = w / CGFloat(visibleSeconds)
            let centerX = w * 0.50

            ZStack(alignment: .topLeading) {
                Color(nsColor: .init(calibratedWhite: 0.20, alpha: 1.0))
                    .frame(width: w, height: waveH)

                Color(nsColor: .init(calibratedWhite: 0.145, alpha: 1.0))
                    .frame(width: w, height: rulerHeight)
                    .offset(y: waveH)

                waveformCanvas(
                    width: w,
                    waveH: waveH,
                    midY: midY,
                    centerX: centerX,
                    pixelsPerSecond: pixelsPerSecond
                )

                rulerCanvas(
                    width: w,
                    waveH: waveH,
                    centerX: centerX,
                    pixelsPerSecond: pixelsPerSecond
                )

                let headColor: Color = isLive
                    ? Color(red: 1.0, green: 0.27, blue: 0.23)
                    : Color(red: 0.20, green: 0.52, blue: 1.0)

                VStack(spacing: 0) {
                    Circle()
                        .fill(headColor)
                        .frame(width: 6, height: 6)
                    Rectangle()
                        .fill(headColor)
                        .frame(width: 1.8)
                    Circle()
                        .fill(headColor)
                        .frame(width: 6, height: 6)
                }
                .frame(height: waveH + 6)
                .position(x: centerX, y: waveH / 2)

                if (!isLive || isPaused) && duration > 0 {
                    TrackpadScrollView(
                        onScrollDelta: { dx in
                            let dt = -Double(dx / pixelsPerSecond)
                            if let onSeekDelta = onSeekDelta {
                                onSeekDelta(dt)
                            } else {
                                onSeek?(max(0, min(duration, currentTime + dt)))
                            }
                        },
                        onDragDelta: { dx in
                            let dt = -Double(dx / pixelsPerSecond)
                            if let onSeekDelta = onSeekDelta {
                                onSeekDelta(dt)
                            } else {
                                onSeek?(max(0, min(duration, currentTime + dt)))
                            }
                        }
                    )
                    .frame(width: w, height: totalH)
                }
            }
        }
        .clipped()
    }

    @ViewBuilder
    private func waveformCanvas(
        width: CGFloat,
        waveH: CGFloat,
        midY: CGFloat,
        centerX: CGFloat,
        pixelsPerSecond: CGFloat
    ) -> some View {
        Canvas { context, _ in
            let startX = centerX - CGFloat(currentTime) * pixelsPerSecond
            if startX > 0 {
                context.fill(
                    Path(CGRect(x: 0, y: 0, width: min(width, startX), height: waveH)),
                    with: .color(Color.black.opacity(0.16))
                )
            }

            guard !levels.isEmpty else { return }

            let color: Color = isLive
                ? Color(red: 1.0, green: 0.34, blue: 0.28)
                : Color.white.opacity(0.92)
            let barWidth: CGFloat = 1.6
            let maxBarHeight = waveH * 0.66
            var combinedPath = Path()

            if let bps = fixedBarsPerSecond, bps > 0 {
                let secPerBar = 1.0 / bps
                let pxPerBar = CGFloat(secPerBar) * pixelsPerSecond
                let maxBarHeight = waveH * 0.62
                let barW: CGFloat = 1.4
                let splitFuture = isLive && isPaused && currentTime < duration - 0.04
                var keptPath = Path()
                var futurePath = Path()
                for localIdx in 0..<levels.count {
                    let globalIdx = sliceStartIndex + localIdx
                    let x = startX + CGFloat(globalIdx) * pxPerBar
                    guard x >= -barW && x <= width + barW else { continue }
                    let norm = max(0, min(1.0, levels[localIdx]))
                    let barH = norm <= 0.001 ? 1.5 : max(2.0, CGFloat(norm) * maxBarHeight)
                    let rect = CGRect(x: x - barW / 2, y: midY - barH / 2, width: barW, height: barH)
                    if splitFuture && x > centerX + 0.5 {
                        futurePath.addRect(rect)
                    } else {
                        keptPath.addRect(rect)
                    }
                }
                context.fill(keptPath, with: .color(color))
                if splitFuture {
                    context.fill(futurePath, with: .color(color.opacity(0.28)))
                }
                return
            } else {
                guard duration > 0 else { return }
                let barSpacing: CGFloat = 4.2
                let normPeak = max(0.08, maxAmplitude)
                let firstBarIndex = max(0, Int(floor((0 - startX) / barSpacing)))
                let lastBarIndex = Int(ceil((width - startX) / barSpacing))
                let maxBarIndex = Int(ceil(CGFloat(duration) * pixelsPerSecond / barSpacing))
                guard firstBarIndex <= min(maxBarIndex, lastBarIndex) else { return }

                let countMinus1 = Double(levels.count - 1)
                let invDur = 1.0 / max(0.001, duration)
                let secPerBar = Double(barSpacing / pixelsPerSecond)

                for barIdx in firstBarIndex...min(maxBarIndex, lastBarIndex) {
                    let x = startX + CGFloat(barIdx) * barSpacing
                    guard x >= -barWidth && x <= width + barWidth else { continue }
                    let timeSec = Double(barIdx) * secPerBar
                    let frac = max(0, min(0.999999, timeSec * invDur))
                    let samplePos = frac * countMinus1
                    let lo = Int(samplePos)
                    let hi = min(levels.count - 1, lo + 1)
                    let t = Float(samplePos - Double(lo))
                    let rawAmp = levels[lo] * (1 - t) + levels[hi] * t
                    let norm = min(1.0, rawAmp / normPeak)
                    let barH = max(2, CGFloat(norm) * maxBarHeight)
                    combinedPath.addRect(
                        CGRect(x: x - barWidth / 2, y: midY - barH / 2, width: barWidth, height: barH)
                    )
                }
            }

            context.fill(combinedPath, with: .color(color))
        }
        .frame(width: width, height: waveH)
    }

    @ViewBuilder
    private func rulerCanvas(
        width: CGFloat,
        waveH: CGFloat,
        centerX: CGFloat,
        pixelsPerSecond: CGFloat
    ) -> some View {
        Canvas { context, _ in
            let startX = centerX - CGFloat(currentTime) * pixelsPerSecond
            let minSec = max(0, Int(floor(currentTime - Double(centerX / pixelsPerSecond) - 1)))
            let maxSec = Int(ceil(currentTime + Double((width - centerX) / pixelsPerSecond) + 1))

            var majorTicks = Path()
            var minorTicks = Path()

            for sec in minSec...max(minSec, maxSec) {
                let x = startX + CGFloat(sec) * pixelsPerSecond
                if x >= -20 && x <= width + 20 {
                    majorTicks.addRect(CGRect(x: x - 0.5, y: 0, width: 1, height: 6))
                    let m = sec / 60
                    let s = sec % 60
                    let label = Text(String(format: "%d:%02d", m, s))
                        .font(.system(size: 10, weight: .regular).monospacedDigit())
                        .foregroundColor(.white.opacity(0.5))
                    context.draw(label, at: CGPoint(x: x + 1, y: 15), anchor: .center)
                }
                for q in 1...3 {
                    let tx = x + CGFloat(q) * (pixelsPerSecond * 0.25)
                    if tx >= 0 && tx <= width {
                        minorTicks.addRect(CGRect(x: tx - 0.4, y: 0, width: 0.8, height: 3.5))
                    }
                }
            }
            context.fill(majorTicks, with: .color(.white.opacity(0.26)))
            context.fill(minorTicks, with: .color(.white.opacity(0.14)))
        }
        .frame(width: width, height: rulerHeight)
        .offset(y: waveH)
    }
}

struct OverviewMinimapView: View {
    let levels: [Float]
    let maxAmplitude: Float
    let duration: Double
    let currentTime: Double
    var isLive: Bool = false
    var isPaused: Bool = false
    var onSeek: ((Double) -> Void)?

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let midY = h / 2
                let liveSpan = max(15.0, duration)
                let fillWidth = isLive ? (w * CGFloat(min(1.0, max(0.0, duration / liveSpan)))) : w
                let headX: CGFloat = isLive
                    ? (w * CGFloat(min(1.0, max(0.0, currentTime / liveSpan))))
                    : (duration > 0 ? w * CGFloat(max(0, min(1, currentTime / duration))) : 0)

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(nsColor: .init(calibratedWhite: 0.17, alpha: 1.0)))

                    Canvas { context, _ in
                        guard !levels.isEmpty, fillWidth > 1 else { return }
                        let barSpacing: CGFloat = 3.0
                        let barCount = max(1, Int(fillWidth / barSpacing))
                        let normPeak: Float = isLive ? 1.0 : max(0.08, maxAmplitude)
                        let color: Color = isLive
                            ? Color(red: 1.0, green: 0.34, blue: 0.28).opacity(0.90)
                            : .white.opacity(0.82)

                        let splitFuture = isLive && isPaused && currentTime < duration - 0.04
                        var keptPath = Path()
                        var futurePath = Path()
                        for i in 0..<barCount {
                            let idx = min(levels.count - 1, Int(Double(i) / Double(barCount) * Double(levels.count)))
                            let norm = min(1.0, levels[idx] / normPeak)
                            let barH = max(1.5, CGFloat(norm) * (h * 0.68))
                            let x = CGFloat(i) * barSpacing + barSpacing / 2
                            let rect = CGRect(x: x - 0.7, y: midY - barH / 2, width: 1.4, height: barH)
                            if splitFuture && x > headX + 0.5 {
                                futurePath.addRect(rect)
                            } else {
                                keptPath.addRect(rect)
                            }
                        }
                        context.fill(keptPath, with: .color(color))
                        if splitFuture {
                            context.fill(futurePath, with: .color(color.opacity(0.28)))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 5))

                    Rectangle()
                        .fill(isLive ? Color(red: 1.0, green: 0.27, blue: 0.23) : Color(red: 0.20, green: 0.52, blue: 1.0))
                        .frame(width: 2.5, height: h + 6)
                        .cornerRadius(1.2)
                        .position(x: max(1.5, min(w - 1.5, headX)), y: midY)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard (!isLive || isPaused), w > 0, duration > 0 else { return }
                            let maxSpan = isLive ? liveSpan : duration
                            let target = max(0, min(duration, Double(value.location.x / w) * maxSpan))
                            onSeek?(target)
                        }
                )
            }
            .frame(height: 36)

            HStack {
                Text("0:00")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(RecordingItem.formatDuration(duration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}
