import SwiftUI
import ImageIO

/// A SwiftUI view that renders an animated GIF from the app bundle,
/// preserving the original frame timing of each GIF.
/// Uses frame-skipping to cap render rate while keeping animation speed.
struct AnimatedGIFView: View {
    let gifName: String
    let size: CGFloat

    /// Minimum render interval — frames are skipped until this accumulates
    private static let minRenderInterval: TimeInterval = 0.1

    @State private var currentFrame: CGImage?
    @State private var frameDurations: [Double] = []
    @State private var frameCount: Int = 0
    @State private var gifSource: CGImageSource?
    @State private var currentIndex: Int = 0
    @State private var timer: Timer?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let cgImage = currentFrame {
                Image(decorative: cgImage, scale: 1, orientation: .up)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            } else {
                Color.clear.frame(width: size, height: size)
            }
        }
        .onAppear {
            loadGIFMetadata()
            startTimer()
        }
        .onDisappear {
            stopTimer()
            gifSource = nil
            currentFrame = nil
            frameDurations = []
            frameCount = 0
        }
        .onChange(of: gifName) { _, _ in
            stopTimer()
            loadGIFMetadata()
            startTimer()
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                startTimer()
            case .inactive, .background:
                stopTimer()
            @unknown default:
                break
            }
        }
    }

    private func startTimer() {
        guard frameCount > 0, !frameDurations.isEmpty else { return }
        guard timer == nil else { return }

        let interval = frameDurations.indices.contains(currentIndex) ? frameDurations[currentIndex] : 0.03
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in
            advanceFrame()
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// Advance frames, skipping fast frames until minRenderInterval accumulates.
    /// This keeps the original animation speed but reduces render calls.
    private func advanceFrame() {
        guard frameCount > 0 else { return }

        var accumulated: TimeInterval = 0
        var nextIndex = currentIndex

        repeat {
            nextIndex = (nextIndex + 1) % frameCount
            let duration = frameDurations.indices.contains(nextIndex) ? frameDurations[nextIndex] : 0.03
            accumulated += duration

            // If this frame alone exceeds the threshold, render it
            if accumulated >= Self.minRenderInterval {
                updateFrame(at: nextIndex)
                break
            }

            // If we've looped all frames, render the last one
            if nextIndex == currentIndex {
                updateFrame(at: nextIndex)
                break
            }
        } while true

        // Schedule next tick after the accumulated time
        timer = Timer.scheduledTimer(withTimeInterval: accumulated, repeats: false) { _ in
            advanceFrame()
        }
    }

    /// Load only GIF metadata (frame count and durations), not the actual frames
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
        currentIndex = 0

        // Load first frame
        updateFrame(at: 0)
    }

    /// Load a single frame on demand
    private func updateFrame(at index: Int) {
        guard let source = gifSource, index < frameCount else { return }
        if let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) {
            currentFrame = cgImage
            currentIndex = index
        }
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
