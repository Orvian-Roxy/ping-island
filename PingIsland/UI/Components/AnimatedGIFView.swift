import SwiftUI
import ImageIO

/// Renders an animated GIF using the system's NSImageView.
/// The OS handles frame decoding, animation timing, and memory management.
struct AnimatedGIFView: View {
    /// Bundle resource name (fallback when fileURL is nil).
    let gifName: String
    /// Direct file URL — takes priority over gifName.
    let fileURL: URL?
    let size: CGFloat
    /// When non-nil, shows a static frame at the given time (0 = first frame).
    /// When nil, the GIF plays its full animation loop.
    let staticTime: TimeInterval?

    @State private var coordinator = GIFCoordinator()

    init(gifName: String = "", fileURL: URL? = nil, size: CGFloat, staticTime: TimeInterval? = nil) {
        self.gifName = gifName
        self.fileURL = fileURL
        self.size = size
        self.staticTime = staticTime
    }

    var body: some View {
        GIFRepresentable(fileURL: fileURL, gifName: gifName, staticTime: staticTime, coordinator: coordinator)
            .frame(width: size, height: size)
            .clipped()
            .onDisappear {
                coordinator.cleanup()
            }
    }
}

/// Coordinator manages frame-by-frame GIF decoding to minimize memory usage.
/// Only the current frame is decoded at any time, instead of all frames.
@MainActor
final class GIFCoordinator {
    private var timer: Timer?
    private var imageSource: CGImageSource?
    private var frameCount: Int = 0
    private var frameDurations: [Double] = []
    private var currentFrameIndex: Int = 0
    /// Minimum frame duration (caps max frame rate to ~5fps to save CPU, skips frames to maintain speed)
    private static let minFrameDuration: Double = 0.2

    weak var imageView: NSImageView?

    func loadAndAnimate(url: URL, imageView: NSImageView) {
        cleanup()
        self.imageView = imageView

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else {
            if let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                imageView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            return
        }

        imageSource = source
        frameCount = count
        frameDurations = (0..<count).map { i in
            let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [String: Any]
            return max(Self.duration(from: props), Self.minFrameDuration)
        }
        currentFrameIndex = 0

        showFrame(index: 0)
        scheduleNextFrame()
    }

    func showStaticFrame(url: URL, at time: TimeInterval, imageView: NSImageView) {
        cleanup()
        self.imageView = imageView

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return }
        let count = CGImageSourceGetCount(source)
        let index = Self.frameIndex(in: source, frameCount: count, at: time)
        if let cg = CGImageSourceCreateImageAtIndex(source, index, nil) {
            imageView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }

    func cleanup() {
        timer?.invalidate()
        timer = nil
        imageView?.image = nil
        imageSource = nil
        frameCount = 0
        frameDurations = []
    }

    private func showFrame(index: Int) {
        guard let source = imageSource, let imageView else { return }
        if let cg = CGImageSourceCreateImageAtIndex(source, index, nil) {
            imageView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }

    private func scheduleNextFrame() {
        timer?.invalidate()
        guard frameCount > 0 else { return }
        let duration = frameDurations[currentFrameIndex]
        timer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.advanceFrame()
            }
        }
    }

    private func advanceFrame() {
        guard frameCount > 0 else { return }
        // Skip frames to maintain playback speed at lower display frame rate
        let displayInterval = Self.minFrameDuration
        let frameDuration = frameDurations[currentFrameIndex]
        let framesToSkip = max(1, Int(displayInterval / frameDuration))
        currentFrameIndex = (currentFrameIndex + framesToSkip) % frameCount
        showFrame(index: currentFrameIndex)
        scheduleNextFrame()
    }

    static func duration(from props: [String: Any]?) -> Double {
        guard let props else { return 0.03 }
        if let g = props[kCGImagePropertyGIFDictionary as String] as? [String: Any] {
            if let d = (g[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double)
                ?? (g[kCGImagePropertyGIFDelayTime as String] as? Double), d > 0 { return d }
        }
        if let p = props[kCGImagePropertyPNGDictionary as String] as? [String: Any] {
            if let d = (p[kCGImagePropertyAPNGUnclampedDelayTime as String] as? Double)
                ?? (p[kCGImagePropertyAPNGDelayTime as String] as? Double), d > 0 { return d }
        }
        return 0.03
    }

    static func frameIndex(in source: CGImageSource, frameCount count: Int, at time: TimeInterval) -> Int {
        guard count > 0, time > 0 else { return 0 }
        var cursor: TimeInterval = 0
        for i in 0..<count {
            let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [String: Any]
            let d = duration(from: props)
            if time < cursor + d { return i }
            cursor += d
        }
        return count - 1
    }
}

private struct GIFRepresentable: NSViewRepresentable {
    let fileURL: URL?
    let gifName: String
    let staticTime: TimeInterval?
    let coordinator: GIFCoordinator

    func makeNSView(context: Context) -> NSImageView {
        let imageView = NSImageView()
        imageView.imageAlignment = .alignCenter
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.isEditable = false
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        coordinator.imageView = imageView
        load(imageView)
        return imageView
    }

    func updateNSView(_ imageView: NSImageView, context: Context) {
        coordinator.imageView = imageView
        load(imageView)
    }

    static func dismantleNSView(_ imageView: NSImageView, coordinator: ()) {
        imageView.animates = false
        imageView.image = nil
    }

    private func load(_ imageView: NSImageView) {
        let url = fileURL ?? Bundle.main.url(forResource: gifName, withExtension: "gif")
        guard let url else {
            imageView.image = nil
            return
        }

        imageView.animates = false // Disable NSImageView's built-in animation
        if let staticTime {
            coordinator.showStaticFrame(url: url, at: staticTime, imageView: imageView)
        } else {
            coordinator.loadAndAnimate(url: url, imageView: imageView)
        }
    }
}
