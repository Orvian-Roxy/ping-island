import SwiftUI
import ImageIO

/// Global shared timer — now a no-op shell.
/// GIF rendering uses NSImageView; the system handles animation and memory.
@MainActor
final class GIFTimerPool {
    static let shared = GIFTimerPool()
    private init() {}
    func clearAll() {}
}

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

/// Coordinator bridges SwiftUI lifecycle to NSImageView cleanup.
@MainActor
final class GIFCoordinator {
    weak var imageView: NSImageView?

    func cleanup() {
        imageView?.animates = false
        imageView?.image = nil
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

        if let staticTime {
            imageView.animates = false
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let count = CGImageSourceGetCount(source)
                let index = frameIndex(in: source, frameCount: count, at: staticTime)
                if let cg = CGImageSourceCreateImageAtIndex(source, index, nil) {
                    imageView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
            }
        } else {
            imageView.image = NSImage(contentsOf: url)
            imageView.animates = true
        }
    }

    private func frameIndex(in source: CGImageSource, frameCount count: Int, at time: TimeInterval) -> Int {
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

    private func duration(from props: [String: Any]?) -> Double {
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
}
