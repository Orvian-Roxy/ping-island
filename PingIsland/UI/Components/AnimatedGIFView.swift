import SwiftUI
import ImageIO

/// Shared cache for pre-decoded GIF frames — avoids redundant decoding
/// across multiple AnimatedGIFView instances showing the same GIF.
@MainActor
private final class GIFFrameCache {
    static let shared = GIFFrameCache()

    private var cache: [String: CachedGIF] = [:]

    struct CachedGIF {
        let frames: [CGImage]
        let durations: [Double]
        let totalDuration: Double
    }

    func load(gifName: String) -> CachedGIF? {
        if let cached = cache[gifName] { return cached }

        guard let url = Bundle.main.url(forResource: gifName, withExtension: "gif"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        let count = CGImageSourceGetCount(source)
        var frames: [CGImage] = []
        var durations: [Double] = []
        var total: Double = 0

        for i in 0..<count {
            if let img = CGImageSourceCreateImageAtIndex(source, i, nil) {
                frames.append(img)
            }
            let props = GIFProperties(from: source, at: i)
            let d = props.duration > 0 ? props.duration : 0.03
            durations.append(d)
            total += d
        }

        let cached = CachedGIF(frames: frames, durations: durations, totalDuration: total)
        cache[gifName] = cached
        return cached
    }
}

/// Global shared timer for all GIF animations — one timer for all instances.
@MainActor
private final class GIFTimerPool {
    static let shared = GIFTimerPool()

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
/// Pre-decodes all frames once, shares cache across instances.
struct AnimatedGIFView: View {
    let gifName: String
    let size: CGFloat

    private static let tickInterval: TimeInterval = 0.1

    @State private var frames: [CGImage] = []
    @State private var durations: [Double] = []
    @State private var totalDuration: Double = 0
    @State private var currentIndex: Int = 0
    @State private var accumulatedTime: TimeInterval = 0
    @State private var isAnimating = false
    @State private var subscriberKey = UUID().uuidString
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if !frames.isEmpty, frames.indices.contains(currentIndex) {
                Image(decorative: frames[currentIndex], scale: 1, orientation: .up)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            } else {
                Color.clear.frame(width: size, height: size)
            }
        }
        .onAppear {
            loadGIF()
            startAnimating()
        }
        .onDisappear {
            stopAnimating()
        }
        .onChange(of: gifName) { _, _ in
            stopAnimating()
            loadGIF()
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
        guard !isAnimating, !frames.isEmpty else { return }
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

    /// Tick: advance frame index using pre-loaded data — no decoding
    private func tick() {
        guard !frames.isEmpty else { return }

        accumulatedTime += Self.tickInterval

        while accumulatedTime > 0 {
            let duration = durations.indices.contains(currentIndex) ? durations[currentIndex] : 0.03
            guard accumulatedTime >= duration else { break }
            accumulatedTime -= duration
            currentIndex = (currentIndex + 1) % frames.count
        }
    }

    /// Load from shared cache — frames decoded once per gifName
    private func loadGIF() {
        guard let cached = GIFFrameCache.shared.load(gifName: gifName) else {
            frames = []
            return
        }
        frames = cached.frames
        durations = cached.durations
        totalDuration = cached.totalDuration
        currentIndex = 0
        accumulatedTime = 0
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
