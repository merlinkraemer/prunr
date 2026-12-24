import Foundation
import CoreServices
import os

/// Path-count cap before the callback stops collecting paths and flags the
/// batch as dirty. Keeps the callback's allocation profile bounded.
private let fseventsMaxCollectedPaths = 1_024
/// Directory-event ratio above which a batch is treated as dirty (bulk move,
/// tree creation, etc.). Computed only when over `fseventsDirHeavyMinEvents`.
private let fseventsDirHeavyMinEvents = 256
private let fseventsDirHeavyRatio = 0.5

/// Main-actor watcher that manages FSEventStream for file system monitoring with coalesced change detection.
///
/// FSEventsWatcher wraps the low-level FSEventStream API from CoreServices,
/// providing a Swift-async interface with configurable debouncing to prevent
/// spamming callbacks when multiple rapid changes occur.
@MainActor
final class FSEventsWatcher {

    // MARK: - Types

    /// Folders that lately appeared, moved or went away. An install or unzip
    /// reports its new folder once and then thousands of files in it, so later
    /// batches are recognised as part of the same folder.
    struct RecentFolders: Sendable {
        static let limit = 32
        private static let lifetime: TimeInterval = 10 * 60
        private static let cameOrWentFlags = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
        )

        private let watchedPrefixes: [String]
        private var lastSeen: [String: Date] = [:]

        init(watchedRoots: [String]) {
            watchedPrefixes = watchedRoots.map { $0 == "/" ? "/" : $0 + "/" }
        }

        mutating func note(paths: [String], flags: [FSEventStreamEventFlags], at now: Date = Date()) {
            lastSeen = lastSeen.filter { now.timeIntervalSince($0.value) < Self.lifetime }

            let dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
            var added = Set<String>()
            for (path, flag) in zip(paths, flags)
            where flag & dirFlag != 0 && flag & Self.cameOrWentFlags != 0 && !FSEventsNoiseFilter.shouldIgnore(path) {
                if let known = folder(covering: path) {
                    lastSeen[known] = now
                } else {
                    added.insert(path)
                }
            }
            added = Self.topmost(added)
            if added.count > Self.limit {
                // Many packages in one existing folder: that folder is read instead.
                added = Self.topmost(Set(added.map { ($0 as NSString).deletingLastPathComponent }))
            }
            // Never a watched root itself: reading that is the full scan.
            added = added.filter { path in watchedPrefixes.contains { path.hasPrefix($0) } }
            guard !added.isEmpty, added.count <= Self.limit else { return }

            for path in added { lastSeen[path] = now }
            let kept = Self.topmost(Set(lastSeen.keys))
            lastSeen = lastSeen.filter { kept.contains($0.key) }
            if lastSeen.count > Self.limit {
                let newest = lastSeen.sorted { $0.value > $1.value }.prefix(Self.limit)
                lastSeen = Dictionary(uniqueKeysWithValues: Array(newest))
            }
        }

        func folder(covering path: String) -> String? {
            guard !lastSeen.isEmpty else { return nil }
            return Self.firstSelfOrAncestor(of: path) { lastSeen[$0] != nil }
        }

        static func folder(in folders: Set<String>, covering path: String) -> String? {
            firstSelfOrAncestor(of: path) { folders.contains($0) }
        }

        static func topmost(_ paths: Set<String>) -> Set<String> {
            paths.filter { path in
                folder(in: paths, covering: (path as NSString).deletingLastPathComponent) == nil
            }
        }

        private static func firstSelfOrAncestor(of path: String, where matches: (String) -> Bool) -> String? {
            var current = path
            while current.utf8.count > 1 {
                if matches(current) { return current }
                guard let slash = current.lastIndex(of: "/") else { return nil }
                current = String(current[..<slash])
            }
            return nil
        }
    }

    struct ChangeBatch: Sendable {
        /// Capped set of external file paths. Empty when the batch was classified
        /// as `dirty` or fully filtered.
        let changedPaths: Set<URL>
        /// Dropped/kernel-overflow/root-changed signal. Triggers a fallback rescan.
        let requiresFullRescan: Bool
        /// Set when the batch was too large, directory-heavy, or otherwise unsafe
        /// to enumerate path-by-path. The downstream consumer should mark the
        /// tracked root dirty for a delayed reconciliation instead.
        let dirtyReason: String?
        /// Set for a dirty batch whose changes all lie in these folders or in
        /// `changedPaths`. Reading them replaces the full rescan.
        let changedFolders: Set<String>
        /// Raw event count delivered by FSEvents (pre-filter), for diagnostics.
        let rawEventCount: Int

        init(
            changedPaths: Set<URL>,
            requiresFullRescan: Bool,
            dirtyReason: String? = nil,
            changedFolders: Set<String> = [],
            rawEventCount: Int = 0
        ) {
            self.changedPaths = changedPaths
            self.requiresFullRescan = requiresFullRescan
            self.dirtyReason = dirtyReason
            self.changedFolders = changedFolders
            self.rawEventCount = rawEventCount
        }
    }

    /// Opaque pointer to FSEventStream from CoreServices.
    private typealias FSEventStreamRef = OpaquePointer

    nonisolated static func classifyEvents(
        paths eventPaths: [String],
        flags eventFlags: [FSEventStreamEventFlags],
        folders: RecentFolders? = nil,
        rawEventCount: Int? = nil
    ) -> ChangeBatch? {
        var changedPaths = Set<URL>()
        var requiresFullRescan = false
        var dirtyReason: String?
        var dirEventCount = 0
        var externalEventCount = 0

        let droppedFlags =
            FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)
            | FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
        let dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)

        for (pathStr, flagsForEvent) in zip(eventPaths, eventFlags) {
            // Filter Prunr-internal/noise paths before any dirty classification.
            // Internal-only bursts should not be able to mark the tracked root dirty.
            if FSEventsNoiseFilter.shouldIgnore(pathStr) {
                continue
            }

            externalEventCount += 1

            if flagsForEvent & droppedFlags != 0 {
                requiresFullRescan = true
                if dirtyReason == nil { dirtyReason = "stream-dropped" }
            }
            if flagsForEvent & dirFlag != 0 {
                dirEventCount += 1
            }

            // Skip path collection once a dirty reason has been set —
            // downstream will reconcile the whole root.
            if dirtyReason != nil { continue }

            if changedPaths.count >= fseventsMaxCollectedPaths {
                dirtyReason = "path-cap-exceeded"
                changedPaths.removeAll(keepingCapacity: false)
                continue
            }

            let url = URL(fileURLWithPath: pathStr).standardizedFileURL
            changedPaths.insert(url)
        }

        if externalEventCount == 0 && !requiresFullRescan {
            return nil
        }

        // Bulk-move/extract bursts arrive with many directory events. Compute the
        // ratio only from post-filter external events so internal DB churn cannot
        // promote an otherwise ignorable batch.
        if dirtyReason == nil,
           externalEventCount >= fseventsDirHeavyMinEvents,
           Double(dirEventCount) / Double(externalEventCount) >= fseventsDirHeavyRatio {
            dirtyReason = "directory-heavy"
            changedPaths.removeAll(keepingCapacity: false)
        }

        if !requiresFullRescan, let dirtyReason, let folders,
           let covered = coverage(of: eventPaths, by: folders) {
            return ChangeBatch(
                changedPaths: covered.paths,
                requiresFullRescan: false,
                dirtyReason: dirtyReason,
                changedFolders: covered.folders,
                rawEventCount: rawEventCount ?? eventPaths.count
            )
        }

        return ChangeBatch(
            changedPaths: changedPaths,
            requiresFullRescan: requiresFullRescan,
            dirtyReason: dirtyReason,
            rawEventCount: rawEventCount ?? eventPaths.count
        )
    }

    /// Splits a batch into the recent folders it touched and the few paths
    /// outside them. Nil when too much lies outside.
    private nonisolated static func coverage(
        of eventPaths: [String],
        by recent: RecentFolders
    ) -> (folders: Set<String>, paths: Set<URL>)? {
        var folders = Set<String>()
        var paths = Set<URL>()
        var lastPrefix: String?
        for path in eventPaths where !FSEventsNoiseFilter.shouldIgnore(path) {
            if let lastPrefix, path.hasPrefix(lastPrefix) { continue }
            if let folder = recent.folder(covering: path) {
                folders.insert(folder)
                lastPrefix = folder + "/"
                continue
            }
            paths.insert(URL(fileURLWithPath: path).standardizedFileURL)
            guard paths.count <= fseventsMaxCollectedPaths else { return nil }
        }
        return folders.isEmpty ? nil : (folders, paths)
    }

    // MARK: - Properties

    /// The underlying FSEventStream, if created and started.
    private var stream: FSEventStreamRef?

    /// Coalescing interval in seconds (default: 1.0).
    /// Passed through to the FSEvents stream latency so the system can coalesce
    /// callbacks before they reach the app.
    private let coalescingInterval: TimeInterval

    /// Callback invoked when coalesced changes are detected.
    private var onChange: (@MainActor (ChangeBatch) -> Void)?

    /// Paths being watched by this watcher.
    private(set) var pathsToWatch: [URL]

    /// Whether the stream is currently active.
    private(set) var isRunning = false

    /// Callback context storage - needs to be stored to keep it alive
    private var callbackContext: FSEventStreamContext?
    private var callbackInfoPointer: UnsafeMutableRawPointer?

    private nonisolated let eventQueue = DispatchQueue(label: "com.prunr.fsevents", qos: .utility)
    /// Used only on `eventQueue`, which runs one callback at a time.
    private nonisolated(unsafe) var recentFolders: RecentFolders
    // MARK: - Initialization

    /// Creates a new FSEvents watcher for the given paths.
    ///
    /// - Parameters:
    ///   - pathsToWatch: Array of file URLs to monitor for changes
    ///   - coalescingInterval: Seconds to wait before invoking onChange (default: 1.0 for near-realtime)
    init(pathsToWatch: [URL], coalescingInterval: TimeInterval = 1.0) {
        self.pathsToWatch = pathsToWatch
        recentFolders = RecentFolders(watchedRoots: pathsToWatch.map(\.path))
        self.coalescingInterval = coalescingInterval
    }

    // MARK: - Lifecycle

    /// Starts monitoring the configured paths for file system events.
    ///
    /// This creates an FSEventStream, schedules it on its own serial utility queue,
    /// and begins receiving notifications for changes.
    func start() {
        guard !isRunning else { return }

        // Convert URLs to path strings for FSEvents
        let paths = pathsToWatch.map { $0.path as CFString }

        // Create context to pass `self` to the C callback.
        // Balanced by releaseCallbackInfoIfNeeded() in stop() / deinit.
        let contextPtr = Unmanaged.passRetained(self).toOpaque()
        callbackInfoPointer = contextPtr

        // Set up the callback context structure
        var context = FSEventStreamContext(
            version: 0,
            info: contextPtr,
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        callbackContext = context

        // File-level events give us more reliable roots for incremental rescans.
        // NoDefer ensures events are delivered promptly even after a quiet period,
        // rather than being held until the coalescing interval expires.
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagWatchRoot |
            kFSEventStreamCreateFlagNoDefer
        )

        // Create the event stream
        guard let newStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            { (streamRef, clientCallbackInfo, numEvents, eventPaths, eventFlags, eventIds) in
                guard let info = clientCallbackInfo else { return }

                let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue()

                let pathsArray = eventPaths.assumingMemoryBound(to: UnsafeMutableRawPointer.self)
                var pathStrings: [String] = []
                var pathFlags: [FSEventStreamEventFlags] = []
                pathStrings.reserveCapacity(numEvents)
                pathFlags.reserveCapacity(numEvents)

                for i in 0..<numEvents {
                    let pathPtr = pathsArray[i]
                    let cString = pathPtr.assumingMemoryBound(to: CChar.self)
                    guard let pathStr = String(validatingUTF8: cString) else { continue }
                    pathStrings.append(pathStr)
                    pathFlags.append(eventFlags[i])
                }

                watcher.recentFolders.note(paths: pathStrings, flags: pathFlags)
                guard let changeBatch = FSEventsWatcher.classifyEvents(
                    paths: pathStrings,
                    flags: pathFlags,
                    folders: watcher.recentFolders,
                    rawEventCount: numEvents
                ) else { return }

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        watcher.emitChangeBatch(changeBatch)
                    }
                }
            },
            &context,
            paths as CFArray,
            UInt64(kFSEventStreamEventIdSinceNow),
            coalescingInterval,
            flags
        ) else {
            releaseCallbackInfoIfNeeded()
            return
        }

        stream = newStream

        FSEventStreamSetDispatchQueue(newStream, eventQueue)

        // Start the stream
        if FSEventStreamStart(newStream) {
            isRunning = true
        } else {
            stream = nil
            Self.tearDown(newStream, on: eventQueue)
            releaseCallbackInfoIfNeeded()
        }
    }

    /// Stops monitoring file system events.
    ///
    /// This stops the stream, invalidates it, and cleans up resources.
    func stop() {
        guard let eventStream = stream else {
            isRunning = false
            releaseCallbackInfoIfNeeded()
            return
        }

        isRunning = false
        stream = nil

        Self.tearDown(eventStream, on: eventQueue)

        releaseCallbackInfoIfNeeded()
    }

    /// Runs on the stream's own queue and blocks until no callback can still be
    /// running, so the context pointer is safe to release afterwards. Callbacks
    /// never wait on the main thread, so the synchronous hop cannot deadlock.
    private nonisolated static func tearDown(_ eventStream: FSEventStreamRef, on queue: DispatchQueue) {
        queue.sync {
            FSEventStreamStop(eventStream)
            FSEventStreamInvalidate(eventStream)
            FSEventStreamRelease(eventStream)
        }
    }

    // MARK: - Callback Management

    /// Sets the callback to be invoked when changes are detected.
    ///
    /// The callback is invoked after the coalescing interval elapses without
    /// additional events, providing the coalesced changed paths and whether
    /// the stream reported a dropped/root-changed condition.
    ///
    /// - Parameter callback: Closure taking a coalesced change batch
    func setOnChange(_ callback: @escaping @MainActor (ChangeBatch) -> Void) {
        onChange = callback
    }

    // MARK: - Private Methods

    private func emitChangeBatch(_ batch: ChangeBatch) {
        emitChangeBatch(
            batch.changedPaths,
            requiresFullRescan: batch.requiresFullRescan,
            dirtyReason: batch.dirtyReason,
            changedFolders: batch.changedFolders,
            rawEventCount: batch.rawEventCount
        )
    }

    /// Emits a single coalesced FSEvents callback to the app.
    private func emitChangeBatch(
        _ paths: Set<URL>,
        requiresFullRescan: Bool = false,
        dirtyReason: String? = nil,
        changedFolders: Set<String> = [],
        rawEventCount: Int = 0
    ) {
        guard isRunning else { return }
        if let dirtyReason {
            Logger.fsEvents.notice("FSEvents batch dirty: reason=\(dirtyReason, privacy: .public) folders=\(changedFolders.count) raw=\(rawEventCount)")
        } else {
            Logger.fsEvents.debug("FSEvents batch: paths=\(paths.count) raw=\(rawEventCount) rescan=\(requiresFullRescan)")
        }
        onChange?(ChangeBatch(
            changedPaths: paths,
            requiresFullRescan: requiresFullRescan,
            dirtyReason: dirtyReason,
            changedFolders: changedFolders,
            rawEventCount: rawEventCount
        ))
    }

    // MARK: - Cleanup

    private func releaseCallbackInfoIfNeeded() {
        guard let callbackInfoPointer else { return }
        self.callbackInfoPointer = nil
        callbackContext = nil
        Self.releaseCallbackInfo(callbackInfoPointer)
    }

    private nonisolated static func releaseCallbackInfo(_ callbackInfoPointer: UnsafeMutableRawPointer?) {
        guard let callbackInfoPointer else { return }
        Unmanaged<FSEventsWatcher>.fromOpaque(callbackInfoPointer).release()
    }

    deinit {
        // Clean up stream if still running
        if let eventStream = stream {
            Self.tearDown(eventStream, on: eventQueue)
        }

        Self.releaseCallbackInfo(callbackInfoPointer)
    }
}
