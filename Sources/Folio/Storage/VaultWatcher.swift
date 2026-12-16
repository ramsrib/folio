import Foundation

/// One coalesced file-system change reported by the watcher: the affected path
/// and its raw FSEvents flags. `VaultStore` uses these to re-index just the
/// changed notes instead of rescanning the whole vault per event.
struct VaultEvent: Sendable {
    let path: String
    let flags: UInt32
}

#if os(macOS)
import CoreServices

extension VaultEvent {
    /// The event names a plain file (as opposed to a directory or symlink).
    var isFile: Bool { flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0 }
    var isDirectory: Bool { flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 }

    /// These events can affect the whole vault, even if FSEvents reports them
    /// with the path of an ignored directory.
    var requiresRescan: Bool {
        flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount) != 0
    }
}

/// Watches a vault directory (recursively) and reports which files changed on
/// disk — so edits from git, Obsidian, or any other app show up live.
/// `IgnoreSelf` skips events from our own writes.
@MainActor
final class VaultWatcher {
    private static let eventQueue = DispatchQueue(label: "com.sriramb.folio.watcher", qos: .utility)

    @MainActor
    private final class Delivery {
        let onChange: @MainActor ([VaultEvent]) -> Void
        var isActive = true

        init(onChange: @escaping @MainActor ([VaultEvent]) -> Void) {
            self.onChange = onChange
        }

        func deliver(_ events: [VaultEvent]) {
            if isActive { onChange(events) }
        }
    }

    private let delivery: Delivery
    private var stream: FSEventStreamRef?

    init?(path: String, onChange: @escaping @MainActor ([VaultEvent]) -> Void) {
        let delivery = Delivery(onChange: onChange)
        self.delivery = delivery

        // FSEvents owns a reference to the delivery object until the stream is
        // released. It can decode a batch without accessing the watcher itself.
        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(delivery).toOpaque(),
            retain: { @Sendable info in
                guard let info else { return nil }
                _ = Unmanaged<Delivery>.fromOpaque(info).retain()
                return info
            },
            release: { @Sendable info in
                if let info { Unmanaged<Delivery>.fromOpaque(info).release() }
            },
            copyDescription: nil)

        let callback: FSEventStreamCallback = { @Sendable _, info, count, eventPaths, eventFlags, _ in
            guard let info, count > 0 else { return }
            // UseCFTypes → eventPaths is a CFArray of CFString.
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            let flags = UnsafeBufferPointer(start: eventFlags, count: count)
            let events = (0..<min(paths.count, count)).map { VaultEvent(path: paths[$0], flags: flags[$0]) }
            let delivery = Unmanaged<Delivery>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { delivery.deliver(events) }
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagIgnoreSelf
            | kFSEventStreamCreateFlagUseCFTypes)

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &ctx,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5, flags)
        else { return nil }

        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, Self.eventQueue)
        guard FSEventStreamStart(stream) else {
            stop()
            return nil
        }
    }

    func stop() {
        delivery.isActive = false   // a decoded batch may already be queued for delivery
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    isolated deinit { stop() }
}

#else

extension VaultEvent {
    // iOS has no FSEvents; the stub watcher never fires, so these are inert.
    var isFile: Bool { false }
    var isDirectory: Bool { false }
    var requiresRescan: Bool { true }
}

/// iOS has no FSEvents; live external-change watching is a no-op for now. The
/// type stays available so `VaultStore` compiles unchanged (rely on manual
/// refresh / file coordination later).
@MainActor
final class VaultWatcher {
    init?(path: String, onChange: @escaping @MainActor ([VaultEvent]) -> Void) { nil }
    func stop() {}
}

#endif
