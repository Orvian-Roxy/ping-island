import SwiftUI
import ImageIO

/// A SwiftUI view that renders an animated GIF from the app bundle.
/// Uses TimelineView — only visible views render, frame decoding is cached.
struct AnimatedGIFView: View {
    let gifName: String
    let size: CGFloat

    @State private var frameDurations: [Double] = []
    @State private var prefixSums: [Double] = []   // cumulative durations
    @State private var totalDuration: Double = 0
    @State private var frameCount: Int = 0
    @State private var gifSource: CGImageSource?

    // Cached frame to avoid re-decoding on every display refresh
    @State private var cachedIndex: Int = -1
    @State private var cachedFrame: CGImage?

    var body: some View {
        TimelineView(.animation) { timeline in
            frame(for: timeline.date)
        }
        .onAppear { loadGIFMetadata() }
        .onDisappear {
            gifSource = nil
            cachedFrame = nil
            cachedIndex = -1
            frameDurations = []
            prefixSums = []
            frameCount = 0
        }
        .onChange(of: gifName) { _, _ in
            loadGIFMetadata()
        }
    }

    @ViewBuilder
    private func frame(for date: Date) -> some View {
        if frameCount > 0 {
            let index = frameIndex(for: date)
            let image = cachedImage(at: index)
            if let image {
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            } else {
                Color.clear.frame(width: size, height: size)
            }
        } else {
            Color.clear.frame(width: size, height: size)
        }
    }

    /// Binary search for the frame index at the given date
    private func frameIndex(for date: Date) -> Int {
        guard frameCount > 0, totalDuration > 0 else { return 0 }

        let elapsed = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: totalDuration)

        // Binary search through prefix sums
        var lo = 0, hi = frameCount - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if elapsed < prefixSums[mid] {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        return lo
    }

    /// Return cached frame or decode and cache
    private func cachedImage(at index: Int) -> CGImage? {
        if index == cachedIndex, let cachedFrame {
            return cachedFrame
        }
        guard let source = gifSource, index < frameCount else { return nil }
        let image = CGImageSourceCreateImageAtIndex(source, index, nil)
        cachedFrame = image
        cachedIndex = index
        return image
    }

    private func loadGIFMetadata() {
        guard let url = Bundle.main.url(forResource: gifName, withExtension: "gif"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            frameCount = 0
            frameDurations = []
            prefixSums = []
            return
        }

        gifSource = source
        let count = CGImageSourceGetCount(source)
        frameCount = count

        var durations: [Double] = []
        var sums: [Double] = []
        var cumulative: Double = 0
        for i in 0..<count {
            let props = GIFProperties(from: source, at: i)
            let duration = props.duration > 0 ? props.duration : 0.03
            durations.append(duration)
            cumulative += duration
            sums.append(cumulative)
        }

        frameDurations = durations
        prefixSums = sums
        totalDuration = cumulative
        cachedIndex = -1
        cachedFrame = nil

        if count > 0 {
            cachedFrame = CGImageSourceCreateImageAtIndex(source, 0, nil)
            cachedIndex = 0
        }
    }
}

private struct GIFProperties {
    let duration: Double

    init(from source: CGImageSource, at index: Int) {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any],
              let gifDict = props[kCGImagePropertyGIFDictionary as String] as? [String: Any] else {
            duration = 0.03
            return
        }
        let unclamped = gifDict[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double
        let clamped = gifDict[kCGImagePropertyGIFDelayTime as String] as? Double
        duration = unclamped ?? clamped ?? 0.03
    }
}
