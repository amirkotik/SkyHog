import SwiftUI

/// Ultra-refined Apple Liquid Glass symmetric voice equalizer bars.
struct WaveformView: View {
    let levels: [Float]
    var maxHeight: CGFloat = 14
    var barCount: Int = 11

    var body: some View {
        let sampled = resampledLevels
        HStack(spacing: 2.2) {
            ForEach(Array(sampled.enumerated()), id: \.offset) { index, level in
                let clamped = CGFloat(min(1.0, max(0.14, level)))
                let height = max(3, clamped * maxHeight)
                let centerRatio = 1.0 - abs(Double(index) - Double(max(1, sampled.count - 1)) / 2.0) / max(1.0, Double(sampled.count) / 2.0)

                Capsule(style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.primary.opacity(0.45 + 0.45 * centerRatio),
                                SkyHogColors.accentStart.opacity(0.55 + 0.40 * centerRatio)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 2.2, height: height)
            }
        }
        .frame(height: maxHeight)
        .animation(.interactiveSpring(response: 0.10, dampingFraction: 0.74), value: sampled)
    }

    private var resampledLevels: [Float] {
        guard !levels.isEmpty else {
            return [Float](repeating: 0.14, count: barCount)
        }
        if levels.count == barCount {
            return levels
        }
        return (0..<barCount).map { i in
            let pos = Double(i) * Double(levels.count - 1) / Double(max(1, barCount - 1))
            let idx = min(levels.count - 1, max(0, Int(round(pos))))
            return levels[idx]
        }
    }
}
