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
        Group {
            if staticTime != nil {
                GIFRepresentable(fileURL: fileURL, gifName: gifName, staticTime: staticTime, coordinator: coordinator)
            } else {
                TimelineView(.periodic(from: .now, by: GIFCoordinator.minFrameDuration)) { context in
                    GIFRepresentable(fileURL: fileURL, gifName: gifName, staticTime: nil, coordinator: coordinator, timelineDate: context.date)
                }
            }
        }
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
    private var imageSource: CGImageSource?
    private var frameCount: Int = 0
    private var frameDurations: [Double] = []     // Original durations (uncapped, for skip calculation)
    private var currentFrameIndex: Int = 0
    private var lastFrameTime: Date = .distantPast
    /// Display frame interval (caps rendering frame rate to ~5fps to save CPU, skips frames to maintain speed)
    static let minFrameDuration: Double = 0.2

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
            return Self.duration(from: props) // Keep original duration for skip calculation
        }
        currentFrameIndex = 0

        showFrame(index: 0)
        lastFrameTime = Date()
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
        imageView?.image = nil
        imageSource = nil
        frameCount = 0
        frameDurations = []
        currentFrameIndex = 0
        lastFrameTime = .distantPast
    }

    private func showFrame(index: Int) {
        guard let source = imageSource, let imageView else { return }
        if let cg = CGImageSourceCreateImageAtIndex(source, index, nil) {
            imageView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }

    func advanceFrameIfNeeded(now: Date) {
        guard frameCount > 0, let source = imageSource, let imageView else { return }
        guard now.timeIntervalSince(lastFrameTime) >= Self.minFrameDuration else { return }
        lastFrameTime = now
        // Skip frames to maintain playback speed at lower display frame rate
        let frameDuration = frameDurations[currentFrameIndex]
        let framesToSkip = max(1, Int(Self.minFrameDuration / frameDuration))
        currentFrameIndex = (currentFrameIndex + framesToSkip) % frameCount
        if let cg = CGImageSourceCreateImageAtIndex(source, currentFrameIndex, nil) {
            imageView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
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
    var timelineDate: Date?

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
        if let timelineDate {
            coordinator.advanceFrameIfNeeded(now: timelineDate)
        } else {
            load(imageView)
        }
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
