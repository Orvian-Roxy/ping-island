import SwiftUI
import ImageIO

/// A SwiftUI view that renders an animated GIF from the app bundle.
/// Pre-loads all frames into memory — zero runtime decoding overhead.
struct AnimatedGIFView: View {
    let gifName: String
    let size: CGFloat

    @State private var frames: [CGImage] = []
    @State private var prefixSums: [Double] = []
    @State private var totalDuration: Double = 0

    var body: some View {
        TimelineView(.animation) { timeline in
            frame(for: timeline.date)
        }
        .onAppear { loadGIF() }
        .onDisappear {
            frames = []
            prefixSums = []
        }
        .onChange(of: gifName) { _, _ in loadGIF() }
    }

    @ViewBuilder
    private func frame(for date: Date) -> some View {
        if !frames.isEmpty {
            let index = frameIndex(for: date)
            Image(decorative: frames[index], scale: 1, orientation: .up)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            Color.clear.frame(width: size, height: size)
        }
    }

    private func frameIndex(for date: Date) -> Int {
        guard totalDuration > 0 else { return 0 }
        let elapsed = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: totalDuration)
        var lo = 0, hi = frames.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if elapsed < prefixSums[mid] { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    private func loadGIF() {
        guard let url = Bundle.main.url(forResource: gifName, withExtension: "gif"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            frames = []
            return
        }

        let count = CGImageSourceGetCount(source)
        var loaded: [CGImage] = []
        var sums: [Double] = []
        var cumulative: Double = 0

        for i in 0..<count {
            if let img = CGImageSourceCreateImageAtIndex(source, i, nil) {
                loaded.append(img)
            }
            let props = GIFProperties(from: source, at: i)
            cumulative += props.duration > 0 ? props.duration : 0.03
            sums.append(cumulative)
        }

        frames = loaded
        prefixSums = sums
        totalDuration = cumulative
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
