import SwiftUI
import ImageIO

/// A SwiftUI view that renders an animated GIF from the app bundle,
/// preserving the original frame timing of each GIF.
struct AnimatedGIFView: View {
    let gifName: String
    let size: CGFloat

    @State private var frames: [CGImage] = []
    @State private var frameDurations: [Double] = []
    @State private var startTime: Date?

    var body: some View {
        TimelineView(.animation) { context in
            let idx = frameIndex(at: context.date)
            if let cgImage = frames[safe: idx] {
                Image(decorative: cgImage, scale: 1, orientation: .up)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            } else {
                Color.clear.frame(width: size, height: size)
            }
        }
        .onAppear {
            loadGIF()
        }
        .onChange(of: gifName) { _, _ in
            loadGIF()
        }
    }

    /// Compute which frame to display based on elapsed time since GIF load.
    /// This respects the per-frame duration encoded in the GIF file.
    private func frameIndex(at date: Date) -> Int {
        guard !frames.isEmpty, !frameDurations.isEmpty, let startTime else { return 0 }

        let totalCycleDuration = frameDurations.reduce(0, +)
        guard totalCycleDuration > 0 else { return 0 }

        let elapsed = date.timeIntervalSince(startTime)
        let cyclePosition = elapsed.truncatingRemainder(dividingBy: totalCycleDuration)

        var accumulated: Double = 0
        for (i, duration) in frameDurations.enumerated() {
            accumulated += duration
            if cyclePosition < accumulated {
                return i
            }
        }
        return frames.count - 1
    }

    private func loadGIF() {
        guard let url = Bundle.main.url(forResource: gifName, withExtension: "gif"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            frames = []
            frameDurations = []
            return
        }

        let count = CGImageSourceGetCount(source)
        var loadedFrames: [CGImage] = []
        var loadedDurations: [Double] = []

        for i in 0..<count {
            if let cgImage = CGImageSourceCreateImageAtIndex(source, i, nil) {
                loadedFrames.append(cgImage)
                let props = GIFProperties(from: source, at: i)
                let duration = props.duration > 0 ? props.duration : 0.03
                loadedDurations.append(duration)
            }
        }

        frames = loadedFrames
        frameDurations = loadedDurations
        startTime = Date()
    }
}

private struct GIFProperties {
    /// Duration in seconds. macOS CGImageSource returns GIF delay times in seconds.
    let duration: Double

    init(from source: CGImageSource, at index: Int) {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any],
              let gifDict = props[kCGImagePropertyGIFDictionary as String] as? [String: Any] else {
            duration = 0.03  // 30ms fallback
            return
        }
        let unclamped = gifDict[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double
        let clamped = gifDict[kCGImagePropertyGIFDelayTime as String] as? Double
        duration = unclamped ?? clamped ?? 0.03
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
