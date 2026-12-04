import Foundation
import Photos
import UIKit
import Network
import Combine

enum CloudFetchScope: String, CaseIterable, Identifiable, Codable {
    case allCloudOnly
    case unbackedUpOnly
    case album
    case dateRange
    case selectedMedia

    var id: String { rawValue }
    var title: String {
        switch self {
        case .allCloudOnly: return L10n.text("全部未下载")
        case .unbackedUpOnly: return L10n.text("仅未备份项")
        case .album: return L10n.text("指定相册")
        case .dateRange: return L10n.text("日期范围")
        case .selectedMedia: return L10n.text("指定媒体")
        }
    }
}

enum CloudFetchItemState: String, Codable {
    case queued, fetching, done, failed, skipped
}

struct CloudFetchQueueItem: Codable, Identifiable {
    var id: String { localIdentifier }
    var localIdentifier: String
    var stamp: String
    var state: CloudFetchItemState
    var priorityUnbacked: Bool
    var createdAt: TimeInterval
    var failureDomain: String?
    var failureCode: Int?
    var failureMessage: String?
}

struct CloudFetchFailureGroup: Identifiable {
    let id: String
    let title: String
    let count: Int
    let sampleDetail: String
}

private struct CloudFetchErrorInfo: Sendable {
    let domain: String
    let code: Int
    let message: String
    let isTransientNetwork: Bool
}

/// Standalone iCloud-to-local pre-fetcher, decoupled from Google Photos backup & LiveLink transfer.
/// Never deletes local assets or frees storage; only materializes originals into the system Photos cache.
@MainActor
final class CloudOriginalFetcher: ObservableObject {
    static let shared = CloudOriginalFetcher()

    @Published var scope: CloudFetchScope = .unbackedUpOnly
    @Published var selectedAlbumID: String = ""
    @Published var selectedAssetIDs: Set<String> = []
    @Published var fromDate: Date = Calendar.current.date(byAdding: .month, value: -6, to: Date()) ?? Date()
    @Published var toDate: Date = Date()
    @Published var wifiOnly: Bool = true
    @Published var chargingOnly: Bool = false
    @Published var prioritizeUnbackedUp: Bool = true
    @Published var concurrency: Int = 2

    @Published private(set) var running: Bool = false
    @Published private(set) var paused: Bool = false
    @Published private(set) var statusMessage: String = ""
    @Published private(set) var currentItemName: String = ""
    @Published private(set) var queue: [CloudFetchQueueItem] = []
    @Published private(set) var availableSpaceBytes: Int64 = 0
    @Published private(set) var isOnWiFi: Bool = true
    @Published private(set) var isCharging: Bool = false

    private let minFreeSpaceBytes: Int64 = 2 * 1024 * 1024 * 1024 // 2 GB safety guard
    private let queueURL: URL
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "PicHarbor.cloudFetch.net", qos: .utility)
    private var workerTask: Task<Void, Never>?

    var totalCount: Int { queue.count }
    var doneCount: Int { queue.filter { $0.state == .done }.count }
    var failedCount: Int { queue.filter { $0.state == .failed }.count }
    var skippedCount: Int { queue.filter { $0.state == .skipped }.count }
    var remainingCount: Int { queue.filter { $0.state == .queued || $0.state == .fetching }.count }
    var fraction: Double { totalCount == 0 ? 0 : Double(doneCount + skippedCount) / Double(totalCount) }

    var failureSummaryGroups: [CloudFetchFailureGroup] {
        var counts: [String: Int] = [:]
        var samples: [String: String] = [:]
        for item in queue where item.state == .failed {
            let key = Self.failureCategoryKey(domain: item.failureDomain, code: item.failureCode)
            counts[key, default: 0] += 1
            if samples[key] == nil {
                let dom = item.failureDomain ?? "unknown"
                let code = item.failureCode.map(String.init) ?? "?"
                let msg = item.failureMessage ?? ""
                samples[key] = msg.isEmpty ? "\(dom) (\(code))" : "\(dom) (\(code)): \(msg)"
            }
        }
        return counts
            .map { key, count in
                CloudFetchFailureGroup(
                    id: key,
                    title: Self.failureCategoryTitle(key),
                    count: count,
                    sampleDetail: samples[key] ?? ""
                )
            }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.id < $1.id }
    }

    var failureSummaryLine: String {
        failureSummaryGroups.map { "\($0.title) ×\($0.count)" }.joined(separator: "、")
    }

    private static func failureCategoryKey(domain: String?, code: Int?) -> String {
        guard let domain else { return "other" }
        if domain == NSURLErrorDomain {
            return "network"
        }
        if domain == PHPhotosErrorDomain {
            if let code {
                if code == PHPhotosError.networkAccessRequired.rawValue {
                    return "network"
                }
                if code == PHPhotosError.accessUserDenied.rawValue || code == PHPhotosError.accessRestricted.rawValue {
                    return "permission"
                }
                if code == PHPhotosError.notEnoughSpace.rawValue {
                    return "space"
                }
            }
            return "icloud"
        }
        if domain == NSPOSIXErrorDomain && code == 28 {
            return "space"
        }
        if domain == NSCocoaErrorDomain && code == 640 {
            return "space"
        }
        if domain == NSCocoaErrorDomain && code == 257 {
            return "permission"
        }
        if domain.contains("CloudPhotoLibrary") || domain.contains("CPL") || domain.contains("CKError") {
            return "icloud"
        }
        return "other"
    }

    private static func failureCategoryTitle(_ key: String) -> String {
        switch key {
        case "network": return L10n.text("网络错误")
        case "icloud": return L10n.text("iCloud 未开启或同步暂停")
        case "space": return L10n.text("存储空间不足")
        case "permission": return L10n.text("相册权限受限")
        default: return L10n.text("其他错误")
        }
    }

    private init() {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PicHarbor", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        queueURL = folder.appendingPathComponent("cloud-fetch-queue.json")
        if let data = try? Data(contentsOf: queueURL),
           let decoded = try? JSONDecoder().decode([CloudFetchQueueItem].self, from: data) {
            queue = decoded.map { item in
                var copy = item
                if copy.state == .fetching { copy.state = .queued }
                return copy
            }
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        refreshDeviceConditions()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && !path.isExpensive
            Task { @MainActor [weak self] in
                self?.isOnWiFi = wifi
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    func refreshDeviceConditions() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        if let vals = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let free = vals.volumeAvailableCapacityForImportantUsage {
            availableSpaceBytes = free
        }
        let b = UIDevice.current.batteryState
        isCharging = (b == .charging || b == .full)
    }

    func buildQueue(from assets: [PHAsset], albumAssetIDs: Set<String>?, completedAssetIDs: Set<String>) {
        let scanner = LocalAvailabilityScanner.shared
        let candidates = assets.filter { asset in
            if scanner.isLocalCached(asset) == true { return false }
            switch scope {
            case .allCloudOnly:
                return true
            case .unbackedUpOnly:
                return !completedAssetIDs.contains(asset.localIdentifier)
            case .album:
                return albumAssetIDs?.contains(asset.localIdentifier) ?? false
            case .dateRange:
                guard let d = asset.creationDate ?? asset.modificationDate else { return false }
                let end = Calendar.current.date(byAdding: .day, value: 1, to: toDate) ?? toDate
                return d >= Calendar.current.startOfDay(for: fromDate) && d < end
            case .selectedMedia:
                return selectedAssetIDs.contains(asset.localIdentifier)
            }
        }

        var items = candidates.map { asset in
            CloudFetchQueueItem(
                localIdentifier: asset.localIdentifier,
                stamp: LocalAvailabilityScanner.stamp(for: asset),
                state: .queued,
                priorityUnbacked: !completedAssetIDs.contains(asset.localIdentifier),
                createdAt: (asset.creationDate ?? asset.modificationDate)?.timeIntervalSince1970 ?? 0
            )
        }
        items.sort { a, b in
            if prioritizeUnbackedUp && a.priorityUnbacked != b.priorityUnbacked {
                return a.priorityUnbacked && !b.priorityUnbacked
            }
            return a.createdAt > b.createdAt
        }
        queue = items
        statusMessage = items.isEmpty ? L10n.text("当前范围内没有待拉取的 iCloud 原图。") : L10n.text("已准备 {0} 项待拉取。", [String(items.count)])
        persistQueue()
    }

    /// Switches to `.selectedMedia` scope and enqueues the cloud-only subset of user-picked assets.
    @discardableResult
    func enqueueSelected(assets: [PHAsset], completedAssetIDs: Set<String>) -> Int {
        let scanner = LocalAvailabilityScanner.shared
        let cloudOnly = assets.filter { scanner.isLocalCached($0) != true }
        scope = .selectedMedia
        selectedAssetIDs = Set(cloudOnly.map(\.localIdentifier))
        var existingIDs = Set(queue.map(\.localIdentifier))
        var added = 0
        for asset in cloudOnly where !existingIDs.contains(asset.localIdentifier) {
            existingIDs.insert(asset.localIdentifier)
            queue.append(CloudFetchQueueItem(
                localIdentifier: asset.localIdentifier,
                stamp: LocalAvailabilityScanner.stamp(for: asset),
                state: .queued,
                priorityUnbacked: !completedAssetIDs.contains(asset.localIdentifier),
                createdAt: (asset.creationDate ?? asset.modificationDate)?.timeIntervalSince1970 ?? 0
            ))
            added += 1
        }
        statusMessage = cloudOnly.isEmpty
            ? L10n.text("所选项目均已有本地原图，无需拉取。")
            : L10n.text("已加入 {0} 项指定媒体到拉取队列。", [String(added > 0 ? added : cloudOnly.count)])
        persistQueue()
        return added
    }

    func start() {
        guard !running else { return }
        refreshDeviceConditions()
        if queue.isEmpty { return }
        if !conditionsSatisfied() { return }
        paused = false
        running = true
        statusMessage = L10n.text("正在从 iCloud 拉取原图到本地…")
        MobileDiagnostics.shared.record("cloud_fetch.start", fields: [
            "total": queue.count,
            "remaining": remainingCount,
            "scope": scope.rawValue,
            "wifi_only": wifiOnly,
            "charging_only": chargingOnly,
        ])

        workerTask = Task { [weak self] in
            guard let self else { return }
            let maxWorkers = max(1, min(3, self.concurrency))
            var active = 0
            var nextIdx = 0

            await withTaskGroup(of: (Int, CloudFetchItemState, PHAsset?, CloudFetchErrorInfo?).self) { group in
                while active < maxWorkers, let (idx, localID) = self.dequeueNextIfReady(from: &nextIdx) {
                    active += 1
                    group.addTask(priority: .utility) {
                        let result = await Self.fetchAssetOriginal(localIdentifier: localID)
                        return (idx, result.state, result.asset, result.error)
                    }
                }
                for await (idx, state, asset, errInfo) in group {
                    active = max(0, active - 1)
                    if idx < self.queue.count {
                        self.queue[idx].state = state
                        if state == .done {
                            self.queue[idx].failureDomain = nil
                            self.queue[idx].failureCode = nil
                            self.queue[idx].failureMessage = nil
                            if let asset {
                                LocalAvailabilityScanner.shared.markLocal(asset)
                            }
                        } else if state == .failed {
                            self.queue[idx].failureDomain = errInfo?.domain
                            self.queue[idx].failureCode = errInfo?.code
                            self.queue[idx].failureMessage = errInfo?.message
                            MobileDiagnostics.shared.record("cloud_fetch.item_failed", fields: [
                                "domain": errInfo?.domain ?? "unknown",
                                "code": errInfo?.code ?? 0,
                                "message": errInfo?.message ?? "",
                            ])
                        }
                    }
                    if (self.doneCount + self.failedCount + self.skippedCount) % 10 == 0 {
                        self.persistQueue()
                    }
                    while active < maxWorkers, let (nextItemIdx, nextLocalID) = self.dequeueNextIfReady(from: &nextIdx) {
                        active += 1
                        group.addTask(priority: .utility) {
                            let result = await Self.fetchAssetOriginal(localIdentifier: nextLocalID)
                            return (nextItemIdx, result.state, result.asset, result.error)
                        }
                    }
                }
            }

            self.persistQueue()
            self.running = false
            self.currentItemName = ""
            MobileDiagnostics.shared.record("cloud_fetch.finish", fields: [
                "total": self.totalCount,
                "done": self.doneCount,
                "failed": self.failedCount,
                "skipped": self.skippedCount,
                "paused": self.paused,
            ])
            if self.doneCount > 0 {
                Task { await HarborModel.shared.automaticScan() }
            }
            if !self.paused && self.remainingCount == 0 {
                self.statusMessage = L10n.text("拉取完成：成功 {0}，失败 {1}。", [String(self.doneCount), String(self.failedCount)])
            }
        }
    }

    func pause() {
        paused = true
        workerTask?.cancel()
        workerTask = nil
        for i in queue.indices where queue[i].state == .fetching {
            queue[i].state = .queued
        }
        running = false
        statusMessage = L10n.text("已暂停，可随时继续。")
        persistQueue()
    }

    func retryFailed() {
        for i in queue.indices where queue[i].state == .failed {
            queue[i].state = .queued
            queue[i].failureDomain = nil
            queue[i].failureCode = nil
            queue[i].failureMessage = nil
        }
        persistQueue()
        start()
    }

    func clearQueue() {
        pause()
        queue.removeAll()
        statusMessage = ""
        persistQueue()
    }

    private func dequeueNextIfReady(from nextIdx: inout Int) -> (Int, String)? {
        while nextIdx < queue.count && !Task.isCancelled && !paused {
            let idx = nextIdx
            nextIdx += 1
            guard queue[idx].state == .queued else { continue }
            refreshDeviceConditions()
            if !conditionsSatisfied() {
                paused = true
                return nil
            }
            queue[idx].state = .fetching
            return (idx, queue[idx].localIdentifier)
        }
        return nil
    }

    private func conditionsSatisfied() -> Bool {
        if wifiOnly && !isOnWiFi {
            statusMessage = L10n.text("已暂停：当前非 Wi-Fi 网络。")
            return false
        }
        if chargingOnly && !isCharging {
            statusMessage = L10n.text("已暂停：当前未在充电。")
            return false
        }
        if availableSpaceBytes > 0 && availableSpaceBytes < minFreeSpaceBytes {
            statusMessage = L10n.text("已暂停：设备可用空间不足 2 GB，已触发空间保护。")
            return false
        }
        return true
    }

    private func persistQueue() {
        let snapshot = queue
        let url = queueURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    nonisolated private static func isTransientNetworkError(_ error: NSError) -> Bool {
        if error.domain == NSURLErrorDomain { return true }
        if error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.networkAccessRequired.rawValue { return true }
        return false
    }

    nonisolated private static func fetchAssetOriginal(localIdentifier: String) async -> (state: CloudFetchItemState, asset: PHAsset?, error: CloudFetchErrorInfo?) {
        let fetched: PHAsset? = autoreleasepool {
            PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
        }
        guard let asset = fetched else { return (.skipped, nil, nil) }
        let resources: [PHAssetResource] = autoreleasepool { AssetInformation.resources(asset) }
        guard !resources.isEmpty else { return (.skipped, asset, nil) }

        let retryBackoffs: [UInt64] = [2, 5]
        for resource in resources {
            var attempt = 0
            while true {
                if Task.isCancelled { return (.queued, asset, nil) }
                if let err = await streamMaterialize(resource) {
                    if err.isTransientNetwork && attempt < retryBackoffs.count {
                        let delay = retryBackoffs[attempt]
                        attempt += 1
                        try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                        continue
                    }
                    return (.failed, asset, err)
                }
                break
            }
        }
        return (.done, asset, nil)
    }

    /// Streams resource data with `isNetworkAccessAllowed = true` so iOS Photos materializes
    /// the original into its local library storage, discarding chunks immediately (zero RAM/sandbox copy).
    nonisolated private static func streamMaterialize(_ resource: PHAssetResource) async -> CloudFetchErrorInfo? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let lock = NSLock()
                var resumed = false
                var reqID: PHAssetResourceDataRequestID?
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                let id = PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: { _ in
                    // Chunks are discarded immediately; iOS Photos retains the downloaded original locally.
                }, completionHandler: { error in
                    let shouldResume = lock.withLock { () -> Bool in
                        if resumed { return false }
                        resumed = true
                        return true
                    }
                    guard shouldResume else { return }
                    if let error {
                        let ns = error as NSError
                        let info = CloudFetchErrorInfo(
                            domain: ns.domain,
                            code: ns.code,
                            message: ns.localizedDescription,
                            isTransientNetwork: isTransientNetworkError(ns)
                        )
                        continuation.resume(returning: info)
                    } else {
                        continuation.resume(returning: nil)
                    }
                })
                lock.withLock { reqID = id }
            }
        } onCancel: {
            // Cancellation handled by outer worker task state reset.
        }
    }
}
