import Foundation

/// Watches `~/.codex/sessions/` recursively for file modifications using FSEvents.
/// Triggers a callback when rollout JSONL files change, enabling near-instant usage refresh.
final class CodexUsageFileWatcher {
    private var stream: FSEventStreamRef?
    private let callbackBox: CallbackBox

    init(
        directoryURL: URL = CodexUsageLoader.defaultRootURL,
        onChange: @escaping () -> Void
    ) {
        let box = CallbackBox(onChange)
        self.callbackBox = box

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, contextInfo, _, paths, _, _ in
            guard let contextInfo else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(contextInfo).takeUnretainedValue()
            let pathArray = unsafeBitCast(paths, to: CFArray.self)
            for i in 0..<CFArrayGetCount(pathArray) {
                let path = Unmanaged<CFString>.fromOpaque(CFArrayGetValueAtIndex(pathArray, i)).takeUnretainedValue() as String
                if path.hasSuffix(".jsonl") {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                        box.onChange()
                    }
                    return
                }
            }
        }

        guard let stream = FSEventStreamCreate(
            nil,
            callback,
            &context,
            [directoryURL.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        ) else {
            self.stream = nil
            return
        }

        FSEventStreamSetDispatchQueue(stream, .global(qos: .utility))
        FSEventStreamStart(stream)
        self.stream = stream
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit {
        stop()
    }
}

private final class CallbackBox {
    let onChange: () -> Void
    init(_ onChange: @escaping () -> Void) { self.onChange = onChange }
}
