import SwiftUI
import ImageIO

/// Global shared timer for all GIF animations — one timer for all instances.
@MainActor
final class GIFTimerPool {
    static let shared = GIFTimerPool()

    /// Fixed render rate
    private let interval: TimeInterval = 0.1
    private var timer: Timer?
    private var subscribers: [String: () -> Void] = [:]

    private init() {}

    func subscribe(key: String, tick: @escaping () -> Void) {
        subscribers[key] = tick
        print("[GIFTimerPool] subscribe: \(key.prefix(8)) total=\(subscribers.count)")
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
        let existed = subscribers.removeValue(forKey: key) != nil
        print("[GIFTimerPool] unsubscribe: \(key.prefix(8)) existed=\(existed) remaining=\(subscribers.count)")
        if subscribers.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    /// Remove all subscribers and stop the timer. Call when menu closes.
    func clearAll() {
        let count = subscribers.count
        subscribers.removeAll()
        timer?.invalidate()
        timer = nil
        if count > 0 {
            print("[GIFTimerPool] clearAll: removed \(count) subscribers")
        }
    }
}

/// A SwiftUI view that renders an animated GIF from the app bundle.
/// Uses a shared global timer to minimize CPU usage across multiple instances.
/// Frames are pre-decoded on load so the tick path only switches indices.
struct AnimatedGIFView: View {
    let gifName: String
    let size: CGFloat
    /// When non-nil, freezes the animation at the given time (0 = first frame).
    /// Used by the energy governor's `.staticFrames` level.
    let staticTime: TimeInterval?

    private static let tickInterval: TimeInterval = 0.1

    @State private var currentFrame: CGImage?
    @State private var frames: [CGImage] = []
    @State private var frameDurations: [Double] = []
    @State private var frameCount: Int = 0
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
            print("[GIF] onAppear: \(gifName) key=\(subscriberKey.prefix(8))")
            loadGIFMetadata()
            if staticTime == nil {
                startAnimating()
            }
        }
        .onDisappear {
            print("[GIF] onDisappear: \(gifName) key=\(subscriberKey.prefix(8)) frames=\(frames.count)")
            stopAnimating()
            currentFrame = nil
            frames = []
            frameDurations = []
            frameCount = 0
        }
        .onChange(of: gifName) { _, _ in
            stopAnimating()
            loadGIFMetadata()
            if staticTime == nil {
                startAnimating()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard staticTime == nil else { return }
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
            currentIndex = nextIndex
            if frames.indices.contains(nextIndex) {
                currentFrame = frames[nextIndex]
            }
        }
    }

    private func loadGIFMetadata() {
        guard let url = Bundle.main.url(forResource: gifName, withExtension: "gif"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            frameCount = 0
            frameDurations = []
            frames = []
            return
        }

        let count = CGImageSourceGetCount(source)
        frameCount = count

        var loadedFrames: [CGImage] = []
        var loadedDurations: [Double] = []
        loadedFrames.reserveCapacity(count)
        loadedDurations.reserveCapacity(count)

        for i in 0..<count {
            if let cgImage = CGImageSourceCreateImageAtIndex(source, i, nil) {
                loadedFrames.append(cgImage)
            }
            let props = GIFProperties(from: source, at: i)
            let duration = props.duration > 0 ? props.duration : 0.03
            loadedDurations.append(duration)
        }

        frames = loadedFrames
        frameDurations = loadedDurations
        currentIndex = 0
        accumulatedTime = 0

        currentFrame = frames.first
    }
}

private struct GIFProperties {
    let duration: Double

    init(from source: CGImageSource, at index: Int) {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] else {
            duration = 0.03
            return
        }

        // Try GIF dictionary first (for .gif files)
        if let gifDict = props[kCGImagePropertyGIFDictionary as String] as? [String: Any] {
            let unclamped = gifDict[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double
            let clamped = gifDict[kCGImagePropertyGIFDelayTime as String] as? Double
            if let d = unclamped ?? clamped, d > 0 {
                duration = d
                return
            }
        }

        // Try PNG dictionary (for APNG files)
        if let pngDict = props[kCGImagePropertyPNGDictionary as String] as? [String: Any] {
            let unclamped = pngDict[kCGImagePropertyAPNGUnclampedDelayTime as String] as? Double
            let clamped = pngDict[kCGImagePropertyAPNGDelayTime as String] as? Double
            if let d = unclamped ?? clamped, d > 0 {
                duration = d
                return
            }
        }

        duration = 0.03
    }
}
