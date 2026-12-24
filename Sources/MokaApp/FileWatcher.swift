import Foundation
import CoreServices
import MokaCore

/// Recursive FSEvents watcher. Delivers batches of changes on the main queue.
///
/// One that follows another is also told what happened in between. That means going through the history of the whole
/// disk, which can take many seconds, so a stream of its own does it and what changes meanwhile is told at once.
final class FileWatcher {
    private let callback: (FileChanges) -> Void
    private var live: EventStream?
    private var history: EventStream?
    /// The newest event of the live stream, which is only good to go on from once nothing older is missing.
    private var newest: FSEventStreamEventId
    private var liveHasStarted = false
    /// Everything up to this event has been told: a later watcher that starts here misses nothing.
    private(set) var lastEvent: FSEventStreamEventId

    var isCatchingUp: Bool { history != nil }

    /// - Parameter since: `lastEvent` of the watcher this one follows; nil watches from now on.
    init(path: String, since: FSEventStreamEventId? = nil, latency: TimeInterval = 0.4, callback: @escaping (FileChanges) -> Void) {
        self.callback = callback
        newest = FSEventsGetCurrentEventId()
        lastEvent = since ?? newest
        live = EventStream(path: path, since: newest, latency: latency) { [weak self] in self?.took($0, live: true) }
        if let since { history = EventStream(path: path, since: since, latency: latency) { [weak self] in self?.took($0, live: false) } }
    }

    private func took(_ batch: EventStream.Batch, live isLive: Bool) {
        if isLive {
            newest = max(newest, batch.newest)
            if batch.endsHistory { liveHasStarted = true }
        } else if batch.endsHistory {
            history?.stop()
            history = nil
        }
        if history == nil, liveHasStarted { lastEvent = newest }
        if !batch.changes.isEmpty { callback(batch.changes) }
    }

    func stop() {
        live?.stop(); history?.stop()
    }

    deinit { stop() }
}

/// One FSEvents stream. It is read on a queue of its own: the system drops events when their reader is busy for a second,
/// as the main thread can be, and then only says that something changed somewhere.
private final class EventStream {
    struct Batch {
        var changes: FileChanges = []
        var newest: FSEventStreamEventId = 0
        /// What had happened before the stream started has all been told.
        var endsHistory = false
    }

    private final class Reader {
        private let lock = NSLock()
        private var waiting: Batch?
        /// Main queue only; nil once stopped, so nothing that was on its way arrives after that.
        var deliver: ((Batch) -> Void)?

        func read(_ paths: [String], _ flags: UnsafePointer<FSEventStreamEventFlags>, _ ids: UnsafePointer<FSEventStreamEventId>) {
            lock.lock(); defer { lock.unlock() }
            let isFirst = waiting == nil
            var batch = waiting ?? Batch()
            waiting = nil   // changed in place, not copied
            for (i, path) in paths.enumerated() {
                func has(_ flag: Int) -> Bool { flags[i] & FSEventStreamEventFlags(flag) != 0 }
                batch.newest = max(batch.newest, ids[i])
                if has(kFSEventStreamEventFlagHistoryDone) { batch.endsHistory = true; continue }   // names no file
                if has(kFSEventStreamEventFlagMustScanSubDirs) { batch.changes.unlisted.append(path); continue }
                batch.changes.paths.append(path)
                if has(kFSEventStreamEventFlagItemIsDir), has(kFSEventStreamEventFlagItemRenamed) || has(kFSEventStreamEventFlagItemCloned) {
                    batch.changes.whole.insert(path)
                }
            }
            waiting = batch
            guard isFirst else { return }
            DispatchQueue.main.async { [self] in
                lock.lock()
                let batch = waiting
                waiting = nil
                lock.unlock()
                if let batch { deliver?(batch) }
            }
        }
    }

    private let reader = Reader()
    private let queue = DispatchQueue(label: "moka.file-watcher", qos: .userInitiated)
    private var stream: FSEventStreamRef?

    init(path: String, since: FSEventStreamEventId, latency: TimeInterval, deliver: @escaping (Batch) -> Void) {
        reader.deliver = deliver
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(reader).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        stream = FSEventStreamCreate(nil, { _, info, count, paths, flags, ids in
            guard let info, let paths = unsafeBitCast(paths, to: NSArray.self) as? [String], paths.count == count else { return }
            Unmanaged<Reader>.fromOpaque(info).takeUnretainedValue().read(paths, flags, ids)
        }, &context, [path] as CFArray, since, latency, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
    }

    func stop() {
        reader.deliver = nil
        guard let stream else { return }
        self.stream = nil
        queue.sync {   // so that none is being read while the reader goes
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    deinit { stop() }
}
