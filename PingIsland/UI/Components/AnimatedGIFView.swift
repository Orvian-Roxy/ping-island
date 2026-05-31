import SwiftUI
import ImageIO

/// Global shared timer for all GIF animations — one timer for all instances.
@MainActor
private final class GIFTimerPool {
    static let shared = GIFTimerPool()

    /// Fixed render rate
    private let interval: TimeInterval = 0.1
    private var timer: Timer?
    private var subscribers: [String: () -> Void] = [:]

    private init() {}

    func subscribe(key: String, tick: @escaping () -> Void) {
        subscribers[key] = tick
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                guard let self else { return }
                for handler in self.subscribers.values {
                    handler()
                }
            }
        }
    }

    func unsubscribe(key: String) {
        subscribers.removeValue(forKey: key)
        if subscribers.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }
}

/// A SwiftUI view that renders an animated GIF from the app bundle.
/// Uses a shared global timer to minimize CPU usage across multiple instances.
struct AnimatedGIFView: View {
    let gifName: String
    let size: CGFloat

    private static let tickInterval: TimeInterval = 0.1

    @State private var currentFrame: CGImage?
    @State private var frameDurations: [Double] = []
    @State private var frameCount: Int = 0
    @State private var gifSource: CGImageSource?
    @State private var currentIndex: Int = 0
    @State private var accumulatedTime: TimeInterval = 0
    @State private var isAnimating = false
    @State private var subscriberKey = UUID().uuidString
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
            startAnimating()
        }
        .onDisappear {
            stopAnimating()
            gifSource = nil
            currentFrame = nil
            frameDurations = []
            frameCount = 0
        }
        .onChange(of: gifName) { _, _ in
            stopAnimating()
            loadGIFMetadata()
            startAnimating()
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                startAnimating()
            case .inactive, .background:
                stopAnimating()
            @unknown default:
                break
            }
        }
    }

    private func startAnimating() {
        guard !isAnimating, frameCount > 0 else { return }
        isAnimating = true
        accumulatedTime = 0
        let key = subscriberKey
        GIFTimerPool.shared.subscribe(key: key) { [self] in
            tick()
        }
    }

    private func stopAnimating() {
        guard isAnimating else { return }
        isAnimating = false
        GIFTimerPool.shared.unsubscribe(key: subscriberKey)
    }

    private func tick() {
        guard frameCount > 0 else { return }

        accumulatedTime += Self.tickInterval

        while accumulatedTime > 0 {
            let duration = frameDurations.indices.contains(currentIndex) ? frameDurations[currentIndex] : 0.03
            guard accumulatedTime >= duration else { break }

            accumulatedTime -= duration
            let nextIndex = (currentIndex + 1) % frameCount
            updateFrame(at: nextIndex)
        }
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
        currentIndex = 0
        accumulatedTime = 0

        updateFrame(at: 0)
    }

    private func updateFrame(at index: Int) {
        guard let source = gifSource, index < frameCount else { return }
        if let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) {
            currentFrame = cgImage
            currentIndex = index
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
