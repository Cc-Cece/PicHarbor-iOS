import Foundation
import Photos
import Combine

/// Background, throttled local-original availability scanner with persistent stamp cache.
/// Determines whether each PHAsset's primary resource is materialized locally on device
/// (first non-empty chunk with `isNetworkAccessAllowed = false` -> cancel immediately).
@MainActor
final class LocalAvailabilityScanner: ObservableObject {
    static let shared = LocalAvailabilityScanner()

    @Published private(set) var totalCount: Int = 0
    @Published private(set) var localOriginalCount: Int = 0
    @Published private(set) var cloudOnlyCount: Int = 0
    @Published private(set) var scannedCount: Int = 0
    @Published private(set) var scanning: Bool = false

    private struct CacheEntry: Codable {
        var stamp: String
        var local: Bool
    }

    private let cacheURL: URL
    private var cache: [String: CacheEntry] = [:]
    private var lastRevision: Int = -1
    private var scanTask: Task<Void, Never>?

    private init() {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PicHarbor", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        cacheURL = folder.appendingPathComponent("local-availability-cache.json")
        if let data = try? Data(contentsOf: cacheURL),
           let decoded = try? JSONDecoder().decode([String: CacheEntry].self, from: data) {
            cache = decoded
        }
    }

    static func stamp(for asset: PHAsset) -> String {
        let mod = asset.modificationDate.map { String($0.timeIntervalSince1970.bitPattern) } ?? "0"
        return "\(mod):\(asset.pixelWidth)x\(asset.pixelHeight):\(asset.mediaSubtypes.rawValue)"
    }

    /// Returns cached availability if stamp matches; `nil` when not yet probed.
    func isLocalCached(_ asset: PHAsset) -> Bool? {
        guard let entry = cache[asset.localIdentifier], entry.stamp == Self.stamp(for: asset) else { return nil }
        return entry.local
    }

    /// Returns whether all required original resources (including paired video for Live Photos)
    /// are materialized locally on device, probing on-demand if not yet cached.
    func isLocallyAvailable(_ asset: PHAsset) async -> Bool {
        if let cached = isLocalCached(asset) { return cached }
        let available = await Self.probePrimaryLocal(asset)
        let s = Self.stamp(for: asset)
        let prev = cache[asset.localIdentifier]
        cache[asset.localIdentifier] = CacheEntry(stamp: s, local: available)
        if prev == nil {
            if available { localOriginalCount += 1 } else { cloudOnlyCount += 1 }
            scannedCount += 1
        }
        return available
    }

    func cloudOnlyAssets(in assets: [PHAsset]) -> [PHAsset] {
        assets.filter { isLocalCached($0) == false }
    }

    func localCount(in assets: [PHAsset]) -> Int {
        assets.reduce(0) { $0 + (isLocalCached($1) == true ? 1 : 0) }
    }

    func cloudOnlyCount(in assets: [PHAsset]) -> Int {
        assets.reduce(0) { $0 + (isLocalCached($1) == false ? 1 : 0) }
    }

    func markLocal(_ asset: PHAsset) {
        let s = Self.stamp(for: asset)
        let prev = cache[asset.localIdentifier]
        cache[asset.localIdentifier] = CacheEntry(stamp: s, local: true)
        if prev?.local == false {
            localOriginalCount += 1
            cloudOnlyCount = max(0, cloudOnlyCount - 1)
        }
        persistCache()
    }

    func scheduleScan(assets: [PHAsset], revision: Int, force: Bool = false) {
        guard !assets.isEmpty else {
            totalCount = 0; localOriginalCount = 0; cloudOnlyCount = 0; scannedCount = 0; scanning = false
            return
        }
        if !force && revision == lastRevision && !scanning { return }
        lastRevision = revision
        scanTask?.cancel()

        // Publish immediate cached totals before background incremental probing starts.
        var cachedLocal = 0
        var cachedCloud = 0
        var pending: [(id: String, stamp: String, asset: PHAsset)] = []
        pending.reserveCapacity(assets.count)
        let snapshotCache = cache
        for asset in assets {
            let s = Self.stamp(for: asset)
            if let entry = snapshotCache[asset.localIdentifier], entry.stamp == s {
                if entry.local { cachedLocal += 1 } else { cachedCloud += 1 }
            } else {
                pending.append((asset.localIdentifier, s, asset))
            }
        }
        totalCount = assets.count
        localOriginalCount = cachedLocal
        cloudOnlyCount = cachedCloud
        scannedCount = cachedLocal + cachedCloud

        guard !pending.isEmpty else {
            scanning = false
            return
        }

        scanning = true
        scanTask = Task { [weak self] in
            guard let self else { return }
            let concurrency = 4
            var nextIndex = 0
            var dirtySinceFlush = 0

            await withTaskGroup(of: (String, String, Bool)?.self) { group in
                func enqueueNext(_ group: inout TaskGroup<(String, String, Bool)?>) {
                    guard nextIndex < pending.count, !Task.isCancelled else { return }
                    let item = pending[nextIndex]
                    nextIndex += 1
                    group.addTask(priority: .utility) {
                        let available = await Self.probePrimaryLocal(item.asset)
                        return (item.id, item.stamp, available)
                    }
                }
                for _ in 0..<min(concurrency, pending.count) { enqueueNext(&group) }
                for await result in group {
                    if Task.isCancelled { break }
                    if let (id, stamp, available) = result {
                        self.cache[id] = CacheEntry(stamp: stamp, local: available)
                        if available { self.localOriginalCount += 1 } else { self.cloudOnlyCount += 1 }
                        self.scannedCount += 1
                        dirtySinceFlush += 1
                        if dirtySinceFlush >= 40 {
                            dirtySinceFlush = 0
                            self.persistCache()
                            await Task.yield()
                        }
                    }
                    enqueueNext(&group)
                }
            }
            if !Task.isCancelled {
                // Prune deleted asset IDs from cache.
                let validIDs = Set(assets.map(\.localIdentifier))
                self.cache = self.cache.filter { validIDs.contains($0.key) }
                self.persistCache()
            }
            self.scanning = false
        }
    }

    private func persistCache() {
        let snapshot = cache
        let url = cacheURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// Probes whether all required original resources (still + paired video for Live Photos,
    /// primary resource otherwise) are readable locally without network access.
    /// Cancels immediately upon receiving the first non-empty chunk so zero full-file I/O occurs.
    nonisolated static func probePrimaryLocal(_ asset: PHAsset) async -> Bool {
        let required: [PHAssetResource] = autoreleasepool {
            let all = AssetInformation.resources(asset)
            if asset.mediaSubtypes.contains(.photoLive) {
                return all
            }
            return all.first.map { [$0] } ?? []
        }
        guard !required.isEmpty else { return false }
        for resource in required {
            let ok = await probeResourceLocal(resource)
            if !ok { return false }
        }
        return true
    }

    nonisolated private static func probeResourceLocal(_ resource: PHAssetResource) async -> Bool {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            var requestID: PHAssetResourceDataRequestID?
            let finish: (Bool) -> Void = { value in
                let shouldResume = lock.withLock { () -> Bool in
                    if finished { return false }
                    finished = true
                    return true
                }
                if shouldResume { continuation.resume(returning: value) }
            }
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = false
            let id = PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: { chunk in
                if !chunk.isEmpty {
                    let cancelID = lock.withLock { requestID }
                    if let cancelID { PHAssetResourceManager.default().cancelDataRequest(cancelID) }
                    finish(true)
                }
            }, completionHandler: { error in
                finish(error == nil)
            })
            lock.withLock { requestID = id }
            if lock.withLock({ finished }) {
                PHAssetResourceManager.default().cancelDataRequest(id)
            }
        }
    }
}
