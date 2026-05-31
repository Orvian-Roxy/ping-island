import SwiftUI
import ImageIO

/// A SwiftUI view that renders an animated GIF from the app bundle.
/// Uses SwiftUI TimelineView to drive animation — only visible views render,
/// and frame rate is tied to the display refresh rate.
struct AnimatedGIFView: View {
    let gifName: String
    let size: CGFloat

    @State private var frameDurations: [Double] = []
    @State private var frameCount: Int = 0
    @State private var gifSource: CGImageSource?
    @State private var currentFrame: CGImage?

    var body: some View {
        TimelineView(.animation) { timeline in
            let date = timeline.date
            canvas(for: date)
        }
        .onAppear { loadGIFMetadata() }
        .onDisappear {
            gifSource = nil
            currentFrame = nil
            frameDurations = []
            frameCount = 0
        }
        .onChange(of: gifName) { _, _ in
            loadGIFMetadata()
        }
    }

    @ViewBuilder
    private func canvas(for date: Date) -> some View {
        if frameCount > 0, let image = frame(for: date) {
            Image(decorative: image, scale: 1, orientation: .up)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            Color.clear.frame(width: size, height: size)
        }
    }

    /// Compute which frame to show at the given date by walking durations
    private func frame(for date: Date) -> CGImage? {
        guard frameCount > 0, let source = gifSource else { return nil }

        // Total animation duration
        let totalDuration = frameDurations.reduce(0, +)
        guard totalDuration > 0 else { return nil }

        // Where are we in the loop?
        let elapsed = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: totalDuration)

        // Walk frames to find the right one
        var accumulated: Double = 0
        for i in 0..<frameCount {
            let duration = frameDurations.indices.contains(i) ? frameDurations[i] : 0.03
            accumulated += duration
            if elapsed < accumulated {
                return CGImageSourceCreateImageAtIndex(source, i, nil)
            }
        }

        // Fallback: first frame
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func loadGIFMetadata() {
        guard let url = Bundle.main.url(forResource: gifName, withExtension: "gif"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            frameCount = 0
            frameDurations = []
            return
        }

        gifSource = source
        let count = CGImageSourceGetCount(source)
        frameCount = count

        var loadedDurations: [Double] = []
        for i in 0..<count {
            let props = GIFProperties(from: source, at: i)
            let duration = props.duration > 0 ? props.duration : 0.03
            loadedDurations.append(duration)
        }
        frameDurations = loadedDurations

        // Load first frame
        if count > 0 {
            currentFrame = CGImageSourceCreateImageAtIndex(source, 0, nil)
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
