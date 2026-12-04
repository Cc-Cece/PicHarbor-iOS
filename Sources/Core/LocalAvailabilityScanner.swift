import Foundation
import Photos
import Combine

/// Background, throttled local-original availability scanner with persistent stamp cache.
/// Determines whether each PHAsset's required original resources (still + paired video for Live Photos)
/// are materialized locally on device (first non-empty chunk with `isNetworkAccessAllowed = false` -> cancel immediately).
@MainActor
final class LocalAvailabilityScanner: ObservableObject {
    static let shared = LocalAvailabilityScanner()

    @Published private(set) var totalCount: Int = 0
    @Published private(set) var localOriginalCount: Int = 0
    @Published private(set) var cloudOnlyCount: Int = 0
    @Published private(set) var scannedCount: Int = 0
    @Published private(set) var scanning: Bool = false

    var isIncomplete: Bool {
        totalCount > 0 && scannedCount < totalCount
    }

    private struct CacheEntry: Codable {
        var stamp: String
        var local: Bool
    }

    private let cacheURL: URL
    private var cache: [String: CacheEntry] = [:]
    /// Last known classification per asset ID currently in the active library.
    private var accounted: [String: Bool] = [:]
    private var internalTotal: Int = 0
    private var internalLocal: Int = 0
    private var internalCloud: Int = 0
    private var internalScanned: Int = 0
    private var internalScanning: Bool = false

    private var lastRevision: Int = -1
    private var activePendingIDs: Set<String> = []
    private var scanTask: Task<Void, Never>?
    private var pausedForScroll: Bool = false
    private var resumeScrollTask: Task<Void, Never>?
    private var visiblePriorityIDs: Set<String> = []

    private var lastPublishUptime: TimeInterval = 0
    private var publishTask: Task<Void, Never>?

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

    /// Stable invalidation stamp excluding `modificationDate` (which iCloud sync touches without changing pixels).
    /// Real content edits are invalidated via `PHChange.changedObjects` -> `invalidate(assetIDs:)`.
    static func stamp(for asset: PHAsset) -> String {
        let created = asset.creationDate.map { String(Int64($0.timeIntervalSince1970.rounded())) } ?? "0"
        let dur = Int(asset.duration.rounded())
        return "v2:\(created):\(asset.pixelWidth)x\(asset.pixelHeight):\(asset.mediaSubtypes.rawValue):\(dur)"
    }

    /// Returns cached availability if known; falls back to last known classification even while re-probing
    /// so UI filters/counts never flicker during background revalidation.
    func isLocalCached(_ asset: PHAsset) -> Bool? {
        if let entry = cache[asset.localIdentifier] {
            return entry.local
        }
        return nil
    }

    /// Returns whether all required original resources (including paired video for Live Photos)
    /// are materialized locally on device, probing on-demand if not yet freshly verified.
    func isLocallyAvailable(_ asset: PHAsset) async -> Bool {
        let s = Self.stamp(for: asset)
        if let entry = cache[asset.localIdentifier], entry.stamp == s {
            return entry.local
        }
        let available = await Self.probePrimaryLocal(asset)
        recordProbeResult(id: asset.localIdentifier, stamp: s, available: available)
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
        recordProbeResult(id: asset.localIdentifier, stamp: s, available: true, forcePublish: true)
        persistCache()
    }

    /// Marks changed assets for re-probe without discarding their last known classification.
    func invalidate(assetIDs: Set<String>) {
        guard !assetIDs.isEmpty else { return }
        var changed = false
        for id in assetIDs {
            if var entry = cache[id], !entry.stamp.isEmpty {
                entry.stamp = ""
                cache[id] = entry
                changed = true
            }
        }
        if changed {
            lastRevision = -1
        }
    }

    /// Pauses background probing while the photo grid is actively scrolling; resumes 1s after scroll stops.
    func setGridScrolling(_ scrolling: Bool) {
        resumeScrollTask?.cancel()
        resumeScrollTask = nil
        if scrolling {
            pausedForScroll = true
        } else {
            resumeScrollTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.pausedForScroll = false
            }
        }
    }

    func updateVisiblePriorityIDs(_ ids: Set<String>) {
        visiblePriorityIDs = ids
    }

    private func waitWhileScrolling() async {
        while pausedForScroll && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    func scheduleScan(assets: [PHAsset], revision: Int, force: Bool = false) {
        guard !assets.isEmpty else {
            scanTask?.cancel()
            activePendingIDs.removeAll()
            accounted.removeAll()
            internalTotal = 0
            internalLocal = 0
            internalCloud = 0
            internalScanned = 0
            internalScanning = false
            publishCounts(force: true)
            return
        }

        // Reconcile accounted set & pending list while preserving every asset's last known classification.
        var nextAccounted: [String: Bool] = [:]
        nextAccounted.reserveCapacity(assets.count)
        var freshScanned = 0
        var localCnt = 0
        var cloudCnt = 0
        var pendingPriority: [(id: String, stamp: String, asset: PHAsset)] = []
        var pendingRest: [(id: String, stamp: String, asset: PHAsset)] = []
        pendingRest.reserveCapacity(assets.count)

        for asset in assets {
            let id = asset.localIdentifier
            let s = Self.stamp(for: asset)
            if let entry = cache[id] {
                nextAccounted[id] = entry.local
                if entry.local { localCnt += 1 } else { cloudCnt += 1 }
                if entry.stamp == s {
                    freshScanned += 1
                } else if visiblePriorityIDs.contains(id) {
                    pendingPriority.append((id, s, asset))
                } else {
                    pendingRest.append((id, s, asset))
                }
            } else {
                if visiblePriorityIDs.contains(id) {
                    pendingPriority.append((id, s, asset))
                } else {
                    pendingRest.append((id, s, asset))
                }
            }
        }

        accounted = nextAccounted
        internalTotal = assets.count
        internalLocal = localCnt
        internalCloud = cloudCnt
        internalScanned = freshScanned

        let pending = pendingPriority + pendingRest
        let nextPendingIDs = Set(pending.map(\.id))

        if pending.isEmpty {
            scanTask?.cancel()
            activePendingIDs.removeAll()
            internalScanning = false
            lastRevision = revision
            publishCounts(force: true)
            return
        }

        // Debounce: if already scanning the exact same pending set (or same revision), do not restart.
        if !force && internalScanning && nextPendingIDs == activePendingIDs {
            lastRevision = revision
            publishCounts(force: false)
            return
        }
        if !force && revision == lastRevision && !internalScanning {
            return
        }

        lastRevision = revision
        activePendingIDs = nextPendingIDs
        scanTask?.cancel()
        internalScanning = true
        publishCounts(force: false)

        scanTask = Task { [weak self] in
            guard let self else { return }
            let concurrency = 2
            var nextIndex = 0
            var dirtySinceFlush = 0

            await withTaskGroup(of: (String, String, Bool)?.self) { group in
                while nextIndex < min(concurrency, pending.count) && !Task.isCancelled {
                    await self.waitWhileScrolling()
                    guard !Task.isCancelled else { break }
                    let item = pending[nextIndex]
                    nextIndex += 1
                    group.addTask(priority: .utility) {
                        let available = await Self.probePrimaryLocal(item.asset)
                        return (item.id, item.stamp, available)
                    }
                }
                for await result in group {
                    if Task.isCancelled { break }
                    if let (id, stamp, available) = result {
                        self.recordProbeResult(id: id, stamp: stamp, available: available)
                        dirtySinceFlush += 1
                        if dirtySinceFlush >= 40 {
                            dirtySinceFlush = 0
                            self.persistCache()
                            await Task.yield()
                        }
                    }
                    if nextIndex < pending.count && !Task.isCancelled {
                        await self.waitWhileScrolling()
                        guard !Task.isCancelled else { break }
                        let item = pending[nextIndex]
                        nextIndex += 1
                        group.addTask(priority: .utility) {
                            let available = await Self.probePrimaryLocal(item.asset)
                            return (item.id, item.stamp, available)
                        }
                    }
                }
            }
            if !Task.isCancelled {
                let validIDs = Set(assets.map(\.localIdentifier))
                self.cache = self.cache.filter { validIDs.contains($0.key) }
                self.activePendingIDs.removeAll()
                self.internalScanning = false
                self.persistCache()
                self.publishCounts(force: true)
            }
        }
    }

    private func recordProbeResult(id: String, stamp: String, available: Bool, forcePublish: Bool = false) {
        let wasFresh = (cache[id]?.stamp == stamp)
        let prevAccounted = accounted[id]
        cache[id] = CacheEntry(stamp: stamp, local: available)
        accounted[id] = available

        if let prev = prevAccounted {
            if prev != available {
                if available {
                    internalLocal += 1
                    internalCloud = max(0, internalCloud - 1)
                } else {
                    internalCloud += 1
                    internalLocal = max(0, internalLocal - 1)
                }
            }
        } else {
            if available { internalLocal += 1 } else { internalCloud += 1 }
        }

        if !wasFresh {
            internalScanned = min(internalTotal, internalScanned + 1)
        }
        activePendingIDs.remove(id)
        publishCounts(force: forcePublish)
    }

    private func publishCounts(force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if force || now - lastPublishUptime >= 0.25 {
            publishTask?.cancel()
            publishTask = nil
            lastPublishUptime = now
            applyPublishedCounts()
            return
        }
        guard publishTask == nil else { return }
        publishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.publishTask = nil
            self.lastPublishUptime = ProcessInfo.processInfo.systemUptime
            self.applyPublishedCounts()
        }
    }

    private func applyPublishedCounts() {
        if totalCount != internalTotal { totalCount = internalTotal }
        if localOriginalCount != internalLocal { localOriginalCount = internalLocal }
        if cloudOnlyCount != internalCloud { cloudOnlyCount = internalCloud }
        if scannedCount != internalScanned { scannedCount = internalScanned }
        if scanning != internalScanning { scanning = internalScanning }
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
