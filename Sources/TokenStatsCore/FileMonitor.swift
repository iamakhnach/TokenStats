import CoreServices
import Foundation

public final class FileMonitor {
    private let refresh: () -> Void
    private var stream: FSEventStreamRef?
    private var targets: Set<String> = []
    private var queued: DispatchWorkItem?

    public init(paths urls: [URL], refresh: @escaping () -> Void) throws {
        self.refresh = refresh
        try start(urls)
    }

    deinit {
        queued?.cancel()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private func changed() {
        guard queued == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            queued = nil
            refresh()
        }
        queued = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500), execute: work)
    }

    private func start(_ urls: [URL]) throws {
        targets = Set(urls.map { Self.eventPath($0.standardizedFileURL.resolvingSymlinksInPath().path) })
        let paths = Set(urls.map { url -> String in
            var root = url
            var directory: ObjCBool = false
            while !FileManager.default.fileExists(atPath: root.path, isDirectory: &directory) || !directory.boolValue {
                if root.path == "/" { break }
                root.deleteLastPathComponent()
            }
            return root.resolvingSymlinksInPath().path
        })
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, context, count, eventPaths, flags, _ in
            guard let context else { return }
            let monitor = Unmanaged<FileMonitor>.fromOpaque(context).takeUnretainedValue()
            let names = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            for index in 0..<count {
                if monitor.interested(in: String(cString: names[index]), flags: flags[index]) {
                    monitor.changed()
                    return
                }
            }
        }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, Array(paths) as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.4,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf)
        ) else { throw CocoaError(.featureUnsupported) }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            throw CocoaError(.featureUnsupported)
        }
        self.stream = stream
    }
    private static func eventPath(_ path: String) -> String {
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    private func interested(in rawPath: String, flags: FSEventStreamEventFlags) -> Bool {
        let path = Self.eventPath(rawPath)
        let rescan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagRootChanged)
        if flags & rescan != 0 { return true }
        let hierarchy = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated
            | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
        return targets.contains { target in
            path == target || path.hasPrefix(target + "/")
                || (flags & hierarchy != 0 && target.hasPrefix(path + "/"))
        }
    }

}
