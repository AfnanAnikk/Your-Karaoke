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

        override func hitTest(_ point: NSPoint) -> NSView? {
            return bounds.contains(point) ? self : nil
        }

        override func scrollWheel(with event: NSEvent) {

            let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 10
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10

            if abs(dx) >= abs(dy) * 0.4 && abs(dx) > 0.05 {
                onScrollDelta?(dx)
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
    let duration: Double
    let currentTime: Double
    let isLive: Bool
    let isPaused: Bool
    let gateOpen: Bool
    var onSeek: ((Double) -> Void)?

    private let visibleSeconds: Double = 7.5
    private let rulerHeight: CGFloat = 24

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let totalH = geo.size.height
            let waveH = max(40, totalH - rulerHeight)
            let midY = waveH / 2
            let pixelsPerSecond = w / CGFloat(visibleSeconds)
            let centerX = isLive ? w * 0.72 : w * 0.50

            ZStack(alignment: .topLeading) {

                Color(nsColor: .init(calibratedWhite: 0.20, alpha: 1.0))
                    .frame(width: w, height: waveH)

                Color(nsColor: .init(calibratedWhite: 0.145, alpha: 1.0))
                    .frame(width: w, height: rulerHeight)
                    .offset(y: waveH)

                if isLive {
                    liveWaveformCanvas(width: w, waveH: waveH, midY: midY, centerX: centerX)
                } else {
                    playbackWaveformCanvas(width: w, waveH: waveH, midY: midY, centerX: centerX, pixelsPerSecond: pixelsPerSecond)
                    rulerCanvas(width: w, waveH: waveH, centerX: centerX, pixelsPerSecond: pixelsPerSecond)
                }

                let headColor: Color = isLive
                    ? (isPaused ? .orange : Color(red: 1.0, green: 0.25, blue: 0.23))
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

                if isLive {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(gateOpen ? Color.green : Color.white.opacity(0.3))
                            .frame(width: 6, height: 6)
                        Text(gateOpen ? "Gate Open" : "Gate Closed")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.35), in: Capsule())
                    .position(x: w - 58, y: 18)
                }

                if !isLive && duration > 0 {
                    TrackpadScrollView(
                        onScrollDelta: { dx in

                            let dt = -Double(dx / pixelsPerSecond)
                            let target = max(0, min(duration, currentTime + dt))
                            onSeek?(target)
                        },
                        onDragDelta: { dx in
                            let dt = -Double(dx / pixelsPerSecond)
                            let target = max(0, min(duration, currentTime + dt))
                            onSeek?(target)
                        }
                    )
                    .frame(width: w, height: totalH)
                }
            }
        }
        .clipped()
    }

    @ViewBuilder
    private func liveWaveformCanvas(width: CGFloat, waveH: CGFloat, midY: CGFloat, centerX: CGFloat) -> some View {
        let barSpacing: CGFloat = 4.2
        let barWidth: CGFloat = 1.6
        let visibleCount = max(1, Int(centerX / barSpacing))
        let slice = Array(levels.suffix(visibleCount))

        Canvas { context, _ in
            for (idx, amp) in slice.enumerated() {
                let fromRight = slice.count - 1 - idx
                let x = centerX - CGFloat(fromRight) * barSpacing
                guard x >= 0 else { continue }
                let barH = max(2, CGFloat(min(1, max(0, amp))) * (waveH * 0.72))
                let rect = CGRect(x: x - barWidth / 2, y: midY - barH / 2, width: barWidth, height: barH)
                let color: Color = isPaused
                    ? Color.white.opacity(0.35)
                    : Color(red: 1.0, green: 0.30, blue: 0.27).opacity(0.45 + 0.55 * Double(amp))
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color))
            }
        }
        .frame(width: width, height: waveH)
    }

    @ViewBuilder
    private func playbackWaveformCanvas(
        width: CGFloat,
        waveH: CGFloat,
        midY: CGFloat,
        centerX: CGFloat,
        pixelsPerSecond: CGFloat
    ) -> some View {
        Canvas { context, _ in
            guard !levels.isEmpty, duration > 0 else { return }

            let startX = centerX - CGFloat(currentTime) * pixelsPerSecond
            if startX > 0 {
                context.fill(
                    Path(CGRect(x: 0, y: 0, width: min(width, startX), height: waveH)),
                    with: .color(Color.black.opacity(0.16))
                )
            }

            let barSpacing: CGFloat = 4.0
            let barWidth: CGFloat = 1.5
            let maxAmp = max(0.08, levels.max() ?? 1.0)

            let firstBarIndex = max(0, Int(floor((0 - startX) / barSpacing)))
            let lastBarIndex = Int(ceil((width - startX) / barSpacing))
            let maxBarIndex = Int(ceil(CGFloat(duration) * pixelsPerSecond / barSpacing))

            for barIdx in firstBarIndex...min(maxBarIndex, lastBarIndex) {
                let x = startX + CGFloat(barIdx) * barSpacing
                guard x >= -barWidth && x <= width + barWidth else { continue }
                let timeSec = Double(barIdx) * Double(barSpacing / pixelsPerSecond)
                let frac = max(0, min(0.999999, timeSec / duration))
                let samplePos = frac * Double(levels.count - 1)
                let lo = Int(samplePos)
                let hi = min(levels.count - 1, lo + 1)
                let t = Float(samplePos - Double(lo))
                let rawAmp = levels[lo] * (1 - t) + levels[hi] * t
                let norm = min(1.0, rawAmp / maxAmp)
                let barH = max(2, CGFloat(norm) * (waveH * 0.62))
                let rect = CGRect(x: x - barWidth / 2, y: midY - barH / 2, width: barWidth, height: barH)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(.white.opacity(0.92)))
            }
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

            for sec in minSec...max(minSec, maxSec) {
                let x = startX + CGFloat(sec) * pixelsPerSecond

                if x >= -20 && x <= width + 20 {
                    context.fill(
                        Path(CGRect(x: x - 0.5, y: 0, width: 1, height: 6)),
                        with: .color(Color.white.opacity(0.28))
                    )
                    let m = sec / 60
                    let s = sec % 60
                    let label = Text(String(format: "%d:%02d", m, s))
                        .font(.system(size: 10, weight: .regular, design: .default).monospacedDigit())
                        .foregroundColor(.white.opacity(0.55))
                    context.draw(label, at: CGPoint(x: x + 1, y: 15), anchor: .center)
                }

                for q in 1...3 {
                    let tx = x + CGFloat(q) * (pixelsPerSecond * 0.25)
                    if tx >= 0 && tx <= width {
                        context.fill(
                            Path(CGRect(x: tx - 0.4, y: 0, width: 0.8, height: 3.5)),
                            with: .color(Color.white.opacity(0.16))
                        )
                    }
                }
            }
        }
        .frame(width: width, height: rulerHeight)
        .offset(y: waveH)
    }
}

struct OverviewMinimapView: View {
    let levels: [Float]
    let duration: Double
    let currentTime: Double
    var onSeek: ((Double) -> Void)?

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let midY = h / 2
                let progress = duration > 0 ? max(0, min(1, currentTime / duration)) : 0
                let headX = w * CGFloat(progress)

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(nsColor: .init(calibratedWhite: 0.17, alpha: 1.0)))

                    Canvas { context, _ in
                        guard !levels.isEmpty else { return }
                        let barSpacing: CGFloat = 3.0
                        let barCount = max(1, Int(w / barSpacing))
                        let maxAmp = max(0.08, levels.max() ?? 1.0)

                        for i in 0..<barCount {
                            let idx = min(levels.count - 1, Int(Double(i) / Double(barCount) * Double(levels.count)))
                            let norm = min(1.0, levels[idx] / maxAmp)
                            let barH = max(2, CGFloat(norm) * (h * 0.68))
                            let x = CGFloat(i) * barSpacing + barSpacing / 2
                            let rect = CGRect(x: x - 0.7, y: midY - barH / 2, width: 1.4, height: barH)
                            context.fill(Path(rect), with: .color(.white.opacity(0.82)))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 5))

                    Rectangle()
                        .fill(Color(red: 0.20, green: 0.52, blue: 1.0))
                        .frame(width: 2.5, height: h + 6)
                        .cornerRadius(1.2)
                        .position(x: max(1.5, min(w - 1.5, headX)), y: midY)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard w > 0, duration > 0 else { return }
                            let frac = max(0, min(1, Double(value.location.x / w)))
                            onSeek?(frac * duration)
                        }
                )
            }
            .frame(height: 40)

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
