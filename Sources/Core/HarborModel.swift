import SwiftUI
import Photos
import Combine
import UIKit

@MainActor
final class HarborModel: ObservableObject {
    static let shared = HarborModel()
    let engine = Engine()
    /// Shared business core adapter (harbor_core). Created lazily; every
    /// call is a no-op until boot() probes the core successfully.
    lazy var coreAdapter = HarborCoreAdapter(home: engine.home)
    let library = PhotoLibrary()
    let network = NetworkStatus()
    @Published private(set) var jobs: [BackupJob] = [] {
        didSet {
            if jobs.count != jobPositions.count { rebuildJobPositions() }
            visibleCache = nil; activityCache.removeAll(keepingCapacity: true)
            uploadWorkload = nil; liveTransferCache = nil
        }
    }
    private var jobPositions: [String: Int] = [:]
    private func rebuildJobPositions() {
        jobPositions = Dictionary(uniqueKeysWithValues: jobs.enumerated().map { ($0.element.id, $0.offset) })
    }
    private func appendJobs(_ values: [BackupJob]) {
        let start = jobs.count
        for (offset, value) in values.enumerated() { jobPositions[value.id] = start + offset }
        jobs.append(contentsOf: values)
    }
    private var visibleCache: (account: String, jobs: [BackupJob])?
    private var activityCache: [String: [ActivityBatch]] = [:]
    private var pumping = false
    private var pumpAgain = false
    private var scanning = false
    private var editingQueue = false
    private var scanAgain = false
    private let recovery = QueueRecovery()
    @Published private(set) var recoveryRequired = false
    @Published private(set) var enqueueing = false
    @Published private(set) var enqueueProcessed = 0
    @Published private(set) var enqueueTotal = 0
    private var stopEnqueue = false
    private var progressTimes: [String: Date] = [:]
    @Published private(set) var transferProgress: [String: Double] = [:]
    private var rateTracker = TransferRateTracker()
    private var liveTransferCache: (account: String, ids: Set<String>)?
    private var uploadWorkload: (account: String, value: UploadWorkload)?
    func backupTransferSummary(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> BackupTransferSummary {
        if uploadWorkload?.account != account { uploadWorkload = (account, UploadWorkload(jobs: jobs, account: account)) }
        let allowed = !switching && !updatingNetwork && !recoveryRequired && network.connected && (!settings.wifiOnly || network.wifi)
        return uploadWorkload!.value.summary(tracker: rateTracker, now: now, canTransfer: allowed)
    }
    private var lastStagingSweep = Date.distantPast
    private func lookupJob(_ id: String) -> BackupJob? {
        guard let index = jobPositions[id], jobs.indices.contains(index), jobs[index].id == id else { return nil }
        return jobs[index]
    }
    private func refreshRecovery() {
        recoveryRequired = recovery.requiresReview(account: account, unfinished: jobs.lazy.filter { $0.account == self.account && $0.unfinished && $0.state != .cancelled }.count)
    }
    func continueQueueRecovery() async {
        guard initialized, !switching, !storageFailed, !account.isEmpty else { return }
        recovery.finish(account: account); recoveryRequired = false
        await applyNetworkSettings()
        for task in await transfer.tasks() {
            guard let id = task.taskDescription?.components(separatedBy: ":").first,
                  let value = lookupJob(id), value.transferDisposition(activeAccount: account) == .run,
                  value.settings.wifiOnly == settings.wifiOnly,
                  network.connected, !value.settings.wifiOnly || network.wifi else { continue }
            if task.state == .suspended { task.resume() }
        }
        await replayReceipts(); await automaticScan(); await pump()
    }
    func stopAddingTasks() { stopEnqueue = true; scanAgain = false }

    private(set) var assetStates: [String: AssetBackupState] = [:]
    private(set) var completedAssets = CompletedAssetIndex()
    @Published var settings = BackupSettings()
    @Published private(set) var accounts: [String] = []
    @Published var notice = ""
    @Published private(set) var queueNoticeID = UUID()
    @Published private(set) var queueNoticeCount = 0
    private var savedWifiOnly = true
    @Published var applePairAvailable = false
    @Published var initialized = false
    @Published var storageFailed = false
    @Published private(set) var credentialStorageAvailable = true
    private var store: BackupStore?
    private var mappings: [AlbumMapping] = []
    private var assetIndex: [String: AssetSnapshot] = [:]
    private var settingsGeneration: [String: Int64] = [:]
    private let albumGate = PreparationGate()
    private var workers = Set<String>()
    private var executionLeases: [String: BackupExecutionLease] = [:]
    private var cloudClocks: [String: BackupObservedClock] = [:]
    private var cloudSeconds: [String: Double] = [:]
    private var transferClocks: [String: BackupObservedClock] = [:]
    private var transferWatches: [String: BackupTransferWatch] = [:]
    private var lastBudgetSweep: Double = -100
    @Published private(set) var workerStages: [String: PipelineStage] = [:]
    @Published private(set) var pipelineDevice = PipelineConditions()
    private var memoryWarningUntil: TimeInterval = 0
    private var lastDeviceRead: TimeInterval = -100
    private let bufferBudget = PipelineBufferBudget()
    private struct UploadPlan { var resourceID: String; var plan: [String: Any]; var created: TimeInterval; var modified: Date? }
    private var uploadPlans: [String: UploadPlan] = [:]
    private struct PipelineBoundary: Error {}
    @Published private(set) var pipelineLimits = PipelineLimits(preparation: 0, lookup: 0, upload: 0, commit: 0, confirmation: 0, bufferMB: 64)
    private var resolvedExecutionPolicy = BackupExecutionPolicy()
    private func refreshPipelineDevice(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastDeviceRead >= 10 else { return }
        lastDeviceRead = now
        pipelineDevice = PipelineDeviceMonitor.read(home: engine.home, memoryWarningUntil: memoryWarningUntil)
    }
    func pipelineActivity(ids: Set<String>? = nil) -> [PipelineStage: Int] {
        var sets: [PipelineStage: Set<String>] = [:]
        for (id, phase) in workerStages where ids == nil || ids!.contains(id) { sets[phase, default: []].insert(id) }
        if liveTransferCache?.account != account {
            liveTransferCache = (account, Set(jobs.lazy.filter { $0.account == self.account && $0.state == .transferring }.map(\.id)))
        }
        for id in liveTransferCache!.ids where ids == nil || ids!.contains(id) { sets[.upload, default: []].insert(id) }
        return sets.mapValues(\.count)
    }
    private func handoff(_ stage: PipelineStage, jobID: String) async throws {
        guard workerStages[jobID] != stage else { return }
        guard var value = lookupJob(jobID) else { throw HarborError("JOB_PAUSED") }
        try checkpoint(value)
        value.pipelineStage = stage; value.state = .queued; value.retryAt = nil; value.error = ""
        var budget = value.recovery ?? BackupRecoveryBudget(); budget.handoffs += 1
        try await persist(value, recoveryBudget: budget)
        throw PipelineBoundary()
    }
    private func queueUpload(_ job: BackupJob, resource: MediaResource, plan: [String: Any]) async throws {
        let attrs = try URL(fileURLWithPath: resource.path).resourceValues(forKeys: [.contentModificationDateKey])
        uploadPlans[job.id] = UploadPlan(resourceID: resource.id, plan: plan, created: ProcessInfo.processInfo.systemUptime, modified: attrs.contentModificationDate)
        try await handoff(.upload, jobID: job.id)
    }
    private func uploadPrepared(_ initial: BackupJob) async throws {
        guard let prepared = uploadPlans[initial.id], ProcessInfo.processInfo.systemUptime - prepared.created < 180,
              let index = initial.resources.firstIndex(where: { $0.id == prepared.resourceID }) else {
            uploadPlans.removeValue(forKey: initial.id); try await handoff(.lookup, jobID: initial.id); return
        }
        var value = initial
        let resource = value.resources[index]
        // Hashing was performed by the lookup worker before the plan was prepared.
        let attrs = try URL(fileURLWithPath: resource.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard Int64(attrs.fileSize ?? -1) == resource.size, attrs.contentModificationDate == prepared.modified else { throw HarborError("SOURCE_CHANGED") }
        let free = (try FileManager.default.attributesOfFileSystem(forPath: engine.home.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        let reserved = jobs.lazy.filter { $0.account == self.account && $0.state == .transferring }
            .flatMap(\.resources).filter { $0.transportID != nil }.reduce(Int64(0)) { $0 + $1.size }
        guard free > resource.size + reserved + 64 * 1024 * 1024 else { throw HarborError("DISK_FULL") }
        try checkpoint(value)
        let task = try transfer.create(job: value, resource: resource, plan: prepared.plan, policy: resolvedExecutionPolicy)
        value.state = .transferring; value.resources[index].transportID = task.taskIdentifier; value.failureStage = "transfer_creation"
        value.transferStartedAt = Date()
        value.transferWatch = BackupTransferWatch(taskID: task.taskIdentifier, resourceID: resource.id, policy: resolvedExecutionPolicy)
        transferWatches[value.id] = value.transferWatch; transferClocks[value.id] = nil
        do { try await persist(value) } catch { task.cancel(); throw error }
        uploadPlans.removeValue(forKey: value.id)
        if lookupJob(value.id)?.state == .cancelled { task.cancel() }
        else if lookupJob(value.id)?.state != .paused { task.resume() }
    }
    private var collectedStaging = Set<String>()
    private var exports: [String: ExportControl] = [:]
    private var subscriptions = Set<AnyCancellable>()
    private var timer: Task<Void, Never>?
    private var starting = false
    @Published private(set) var switching = false
    @Published private(set) var updatingNetwork = false
    @Published private(set) var connectionError = ""
    private let transfer = BackgroundTransfer.shared
    var account: String { engine.account }
    var visibleJobs: [BackupJob] {
        if let cache = visibleCache, cache.account == account { return cache.jobs }
        let values = jobs.filter { $0.account == account && $0.activityHidden != true }.sorted { $0.created > $1.created }
        visibleCache = (account, values); return values
    }
    func activityBatches(archived: Bool, source: ActivitySource, status: ActivityStatus) -> [ActivityBatch] {
        let key = "\(account)|\(archived)|\(source.rawValue)|\(status.rawValue)"
        if let cached = activityCache[key] { return cached }
        let result = ActivityBatch.make(activityJobs(archived: archived), source: source, status: status, queueOrder: !archived)
        activityCache[key] = result; return result
    }
    var activeCount: Int { visibleJobs.filter { $0.state.active || $0.state == .queued }.count }
    var completedCount: Int { visibleJobs.filter { $0.state == .completed }.count }
    func activityJobs(archived: Bool) -> [BackupJob] { visibleJobs.filter { ($0.archivedAt != nil) == archived } }
    private var lastArchiveSweep = Date.distantPast
    func archive(_ ids: Set<String>, restoring: Bool = false) async {
        guard initialized, !storageFailed, !switching, let store else { return }
        var changed: [BackupJob] = []
        var updated = jobs
        for index in updated.indices {
            var job = updated[index]
            guard ids.contains(job.id), job.account == account, job.state == .completed,
                  job.activityHidden != true, (job.archivedAt != nil) == restoring else { continue }
            job.archivedAt = restoring ? nil : Date()
            if restoring { job.unarchivedAt = Date() }
            job.updated = Date(); job.generation = (job.generation ?? 0) + 1
            updated[index] = job; changed.append(job)
        }
        guard !changed.isEmpty else { return }
        jobs = updated
        do { try await store.saveJobs(changed) } catch { fatalStorage(error) }
    }
    func autoArchive(force: Bool = false) async {
        guard initialized, !switching, !storageFailed,
              force || Date().timeIntervalSince(lastArchiveSweep) >= 3600 else { return }
        lastArchiveSweep = Date()
        let prefs = ActivityArchivePreferences.shared
        guard prefs.enabled else { return }
        await archive(Set(visibleJobs.filter { $0.shouldAutoArchive(days: prefs.days) }.map(\.id)))
    }
    var stagedBytes: Int64 { jobs.filter { $0.state != .completed && $0.state != .cancelled }.flatMap(\.resources).reduce(0) { $0 + $1.size } }
    init() {
        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: Notification.Name.NSProcessInfoPowerStateDidChange))
            .sink { [weak self] _ in Task { @MainActor in self?.refreshPipelineDevice(force: true); await self?.pump() } }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification).sink { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.memoryWarningUntil = ProcessInfo.processInfo.systemUptime + 120
                self.refreshPipelineDevice(force: true)
                for control in self.exports.values { control.cancel("STAGING_BUFFER_WAIT") }
                await self.pump()
            }
        }.store(in: &subscriptions)
        engine.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        library.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        library.$revision.dropFirst().sink { [weak self] _ in Task { @MainActor in await self?.automaticScan() } }.store(in: &subscriptions)
        network.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        network.$connected.combineLatest(network.$wifi).dropFirst().sink { [weak self] connected, wifi in
            Task { @MainActor in
                guard let self else { return }
                for control in self.exports.values where !connected || (self.settings.wifiOnly && !wifi) { control.cancel("WAITING_NETWORK") }
                for id in self.jobs.filter({ ($0.proxyPort ?? 0) > 0 && $0.state == .transferring && (!connected || ($0.settings.wifiOnly && !wifi)) }).map(\.id) {
                    await self.pause(id)
                    guard var job = self.lookupJob(id) else { continue }
                    for index in job.resources.indices { job.resources[index].transportID = nil }
                    job.state = .waiting; job.error = "WAITING_NETWORK"; job.retryAt = nil
                    try? await self.persist(job); await self.transfer.cancel(jobID: id)
                }
                await self.pump()
            }
        }.store(in: &subscriptions)
        transfer.onReceipt = { [weak self] receipt in Task { @MainActor in await self?.receive(receipt) } }
        transfer.onProgress = { [weak self] sample in
            Task { @MainActor in
                let id = sample.jobID, sent = sample.sent, total = sample.total
                guard let self, let value = self.lookupJob(id), value.account == self.account, total > 0 else { return }
                self.rateTracker.record(sample)
                if var watch = self.transferWatches[id] ?? value.transferWatch, watch.taskID == sample.taskID {
                    watch.progress(sample.sent); self.transferWatches[id] = watch
                }
                let now = Date()
                guard sent >= total || now.timeIntervalSince(self.progressTimes[id] ?? .distantPast) >= 0.5 else { return }
                self.progressTimes[id] = now
                // Progress does not invalidate task sorting/grouping caches.
                self.transferProgress[id] = min(1, Double(sent) / Double(total))
            }
        }
    }
    #if DEBUG
    // In-memory presentation fixtures only: no credentials, repository writes,
    // cloud calls or deletion authorization. Release builds omit this entry.
    func installTaskPresentationFixture() -> Bool {
        guard initialized, account.isEmpty, ProcessInfo.processInfo.arguments.contains("--task-review-fixture") else { return false }
        var policy = BackupSettings(); policy.live = .applePair; policy.strictLiveConfirmation = true
        var live = BackupJob(account: "", assetID: "ui-only-asset", assetRevision: "ui-only", settings: policy)
        live.id = "ui-live"; live.origin = .manual; live.batchID = "ui-review-batch"; live.isLive = true
        live.resources = [MediaResource(role: "original.photo", path: "ui-only", name: L10n.text("界面样本 Live Photo"), remoteKey: "ui-only", confirmed: true),
                          MediaResource(role: "original.pairedVideo", path: "ui-only", name: L10n.text("界面样本视频"), remoteKey: "ui-only", confirmed: true)]
        live.sources = live.resources; live.livePairs = try? LivePairRecord.make(live.resources)
        live.livePairs?[0].confirmed = true; live.livePairs?[0].remoteKey = "ui-only"; live.livePairs?[0].route = "joint"
        live.beginConfirmation(); live.error = "REMOTE_MOTION_NOT_DYNAMIC"
        var done = BackupJob(account: "", assetID: "ui-only-second", assetRevision: "ui-only", settings: BackupSettings())
        done.id = "ui-done"; done.origin = .manual; done.batchID = live.batchID; done.state = .completed; done.verificationLevel = "standard"
        jobs = [live, done]; rebuildJobPositions(); updateAssetStates(jobs)
        if ProcessInfo.processInfo.arguments.contains("--queue-notice-fixture") {
            queueNoticeCount = 2; queueNoticeID = UUID(); notice = L10n.text("已加入备份队列。")
        }
        return true
    }
    #endif
    func backgroundWake() async {
        await boot(); await library.refresh(); await automaticScan(); await pump()
        while !workers.isEmpty && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
    }
    func boot() async {
        guard !initialized && !starting else { return }
        starting = true
        storageFailed = false
        defer { starting = false }
        await engine.boot()
        guard engine.ready else { notice = engine.message; return }
        do {
            let repository = try BackupStore(url: engine.home.appendingPathComponent("backup-v2.sqlite"))
            store = repository
            coreAdapter.configureStore(repository)
            jobs = try await repository.load(BackupJob.self, kind: "job")
            rebuildJobPositions()
            updateAssetStates(jobs)
            mappings = try await repository.load(AlbumMapping.self, kind: "album")
            assetIndex = Dictionary(uniqueKeysWithValues: try await repository.load(AssetSnapshot.self, kind: "asset").map { ($0.id, $0) })
            do { accounts = try KeychainStore.accounts(); credentialStorageAvailable = true }
            catch { accounts = []; credentialStorageAvailable = false; engine.message = error.localizedDescription }
            try await loadSettings()
            refreshRecovery()
            // Unified core (overnight unification): probe once per boot.
            // When the core is unavailable (harbor_core not yet synced)
            // every adapter call is a no-op and jobs fail with a
            // retryable ENGINE_ERROR rather than running business
            // decisions without the core — there is no legacy path.
            // restore() marks in-flight core tasks interrupted; the
            // native restore loop below aligns the native jobs.
            _ = await coreAdapter.probe()
            _ = await coreAdapter.restore()
            // Proxy validation goes through the core when it knows the
            // action; nil means "core does not know it yet" and routing
            // proceeds on the native checks alone. No credentials are
            // ever sent to the core (see HarborCoreAdapter.validateProxy).
            ProxyManager.shared.coreValidator = { [weak self] preferences, primaryPort in
                guard let self else { return false }
                return await self.coreAdapter.validateProxy(preferences: preferences, primaryPort: primaryPort) ?? false
            }
            let capabilities = try await engine.invoke("capabilities")
            applePairAvailable = capabilities["apple_pair"] as? Bool == true
            transfer.activate()
            let existing = await transfer.tasks()
            let receipts = try transfer.pendingReceipts()
            for task in existing {
                guard let id = task.taskDescription?.components(separatedBy: ":").first,
                      let job = lookupJob(id) else { task.cancel(); continue }
                switch job.transferDisposition(activeAccount: account) {
                case .cancel: task.cancel()
                case .pause: task.suspend()
                case .run:
                    if recoveryRequired { task.suspend() }
                    else if job.settings.wifiOnly != settings.wifiOnly { task.suspend() }
                    else if task.state == .suspended { task.resume() }
                }
            }
            let systemJobs = Set(existing.compactMap { $0.taskDescription?.components(separatedBy: ":").first })
            let receiptJobs = Set(receipts.map(\.jobID))
            let transportIDs = Set(existing.map(\.taskIdentifier)).union(receipts.map(\.id))
            var restored: [BackupJob] = []
            for (offset, original) in jobs.enumerated() {
                var value = original
                if value.state.active && !systemJobs.contains(value.id) && !receiptJobs.contains(value.id) {
                    value.state = value.hasConfirmedPairs ? .paired : .queued
                    value.retryAt = Date(timeIntervalSinceNow: 10)
                    value.updated = Date(); value.generation = (value.generation ?? 0) + 1
                    restored.append(value)
                } else if value.state == .paused {
                    var changed = false
                    for index in value.resources.indices {
                        if let id = value.resources[index].transportID, !transportIDs.contains(id) {
                            value.resources[index].transportID = nil; changed = true
                        }
                    }
                    if changed { value.updated = Date(); value.generation = (value.generation ?? 0) + 1; restored.append(value) }
                }
                if offset % QueueScaling.chunkSize == 0 { await Task.yield() }
            }
            try await persistBatch(restored)
            initialized = true
            refreshRecovery()
            await autoArchive(force: true)
            for receipt in receipts { await receive(receipt) }
            await applyNetworkSettings()
            await library.refresh()
            await pump()
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(10))
                    await self?.autoArchive()
                    await self?.pump()
                }
            }
        } catch { fatalStorage(error) }
    }
    private func fatalStorage(_ error: Error) {
        storageFailed = true; notice = L10n.text("任务存储不可用，已停止新任务：{0}", [String(describing: error.localizedDescription)])
    }
    private func persist(_ value: BackupJob, recoveryBudget: BackupRecoveryBudget? = nil) async throws {
        guard let store else { throw HarborError("DATABASE_ERROR") }
        if lookupJob(value.id)?.activityHidden == true && value.activityHidden != true { return }
        var value = value; value.updated = Date()
        value.recovery = recoveryBudget ?? lookupJob(value.id)?.recovery ?? value.recovery
        let previousEvents = value.recovery?.events ?? []
        value.observeRecoveryProgress()
        if value.recovery?.events != previousEvents { BackupExecutionContext.lease?.checkpoint(); cloudSeconds[value.id] = nil }
        value.generation = (lookupJob(value.id)?.generation ?? 0) + 1
        // Publish intent before yielding: pause/cancel must see the latest transport ID.
        if let index = jobPositions[value.id] { jobs[index] = value } else { appendJobs([value]) }
        updateAssetStates([value])
        do {
            try await store.save(value, kind: "job", id: value.id, revision: value.generation ?? 0)
            MobileDiagnostics.shared.record("task.persisted", task: value.id, fields: ["state": value.state.rawValue, "error_code": value.error, "resource_count": value.resources.count, "revision": value.generation ?? 0])
        }
        catch { fatalStorage(error); throw error }
    }
    /// Publish once per bounded transaction, retaining each task's generation.
    private func persistBatch(_ values: [BackupJob], intent: QueueMutation = .replace) async throws {
        guard !values.isEmpty, let store else { return }
        for start in stride(from: 0, to: values.count, by: QueueScaling.chunkSize) {
            var chunk = Array(values[start..<min(start + QueueScaling.chunkSize, values.count)])
            var updated = jobs
            for offset in chunk.indices {
                let proposed = chunk[offset]
                let value = QueueScaling.reconcile(proposed, current: lookupJob(proposed.id), intent: intent)
                if let index = jobPositions[value.id] { updated[index] = value }
                else { updated.append(value) }
                chunk[offset] = value
            }
            jobs = updated; updateAssetStates(chunk)
            try await store.saveJobs(chunk)
            await Task.yield()
        }
    }
    private func loadSettings() async throws {
        guard let store else { return }
        let saved = try await store.load(AccountSettings.self, kind: "settings")
        settingsGeneration = Dictionary(uniqueKeysWithValues: saved.map { ($0.account, $0.generation ?? 0) })
        settings = saved.first(where: { $0.account == account })?.settings ?? BackupSettings()
        uploadPlans = [:]
        cloudClocks = [:]; cloudSeconds = [:]; transferClocks = [:]; transferWatches = [:]; lastBudgetSweep = -100
        rateTracker = TransferRateTracker(); uploadWorkload = nil; transferProgress = [:]; progressTimes = [:]
        lastArchiveSweep = .distantPast
        savedWifiOnly = settings.wifiOnly
        completedAssets.reset(account: account); assetStates = [:]; updateAssetStates(jobs); refreshRecovery()
    }
    private func updateAssetStates(_ values: [BackupJob]) {
        objectWillChange.send()
        completedAssets.include(values, account: account)
        for job in values where job.account == account && job.activityHidden != true {
            if assetStates[job.assetID] == nil || job.created >= assetStates[job.assetID]!.created {
                assetStates[job.assetID] = AssetBackupState(account: job.account, revision: job.assetRevision, state: job.state, created: job.created, skipped: job.skippedExisting)
            }
        }
    }
    struct AccountSettings: Codable { var account: String; var settings: BackupSettings; var generation: Int64? }
    func restorePreferenceDefaults() async {
        guard initialized, !storageFailed, !switching, !updatingNetwork else {
            notice = L10n.text("请等待当前检查或设置更新结束。"); return
        }
        settings = settings.restoringDefaults()
        if await saveSettings() { notice = L10n.text("已恢复默认设置。自动备份已关闭，请重新确认备份范围。") }
    }
    @discardableResult
    func saveSettings() async -> Bool {
        guard let store else { notice = L10n.text("设置尚未就绪，请等待初始化完成后重试。"); return false }
        let targetAccount = account
        let snapshot = settings
        do {
            let generation = (settingsGeneration[targetAccount] ?? 0) + 1
            settingsGeneration[targetAccount] = generation
            try await store.save(AccountSettings(account: targetAccount, settings: snapshot, generation: generation), kind: "settings", id: targetAccount, revision: generation)
            if savedWifiOnly != snapshot.wifiOnly {
                savedWifiOnly = snapshot.wifiOnly
            }
            await applyNetworkSettings()
            await automaticScan(); await pump()
            return true
        } catch { fatalStorage(error); return false }
    }
    private func applyNetworkSettings() async {
        guard !recoveryRequired, initialized, !updatingNetwork, !switching,
              jobs.contains(where: { $0.account == account && $0.unfinished && $0.state != .cancelled && $0.settings.wifiOnly != settings.wifiOnly }) else { return }
        updatingNetwork = true
        for control in exports.values { control.cancel("WAITING_NETWORK") }
        let changedJobs = Set(jobs.filter { $0.account == account && $0.unfinished && $0.settings.wifiOnly != settings.wifiOnly }.map(\.id))
        for task in await transfer.tasks() where changedJobs.contains(task.taskDescription?.components(separatedBy: ":").first ?? "") { task.suspend() }
        // Checkpoints stop workers before another commit/transfer can start.
        while !workers.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        let targetAccount = account
        do {
            var changes: [BackupJob] = [], oldIDs = Set<Int>()
            for var job in jobs where job.account == targetAccount && job.unfinished && job.state != .cancelled && job.settings.wifiOnly != settings.wifiOnly {
                oldIDs.formUnion(job.updateNetwork(wifiOnly: settings.wifiOnly))
                job.updated = Date(); changes.append(job)
            }
            try await persistBatch(changes)
            for task in await transfer.tasks() where oldIDs.contains(task.taskIdentifier) { task.cancel() }
        } catch { fatalStorage(error) }
        // A rapid toggle back can leave the original policy unchanged after
        // the suspension above. Resume only tasks still owned by runnable jobs.
        for task in await transfer.tasks() {
            guard let job = jobs.first(where: { $0.resources.contains { $0.transportID == task.taskIdentifier } }),
                  job.account == account, job.state == .transferring,
                  job.settings.wifiOnly == settings.wifiOnly,
                  task.originalRequest?.allowsCellularAccess == !settings.wifiOnly else { continue }
            if task.state == .suspended { task.resume() }
        }
        updatingNetwork = false
        await replayReceipts()
        await pump()
    }
    @discardableResult
    func connect(_ credential: String) async -> Bool {
        connectionError = ""
        guard !switching && !updatingNetwork && !editingQueue && !engine.busy else { connectionError = HarborError("ACCOUNT_BUSY").localizedDescription; return false }
        guard initialized, !storageFailed else { connectionError = L10n.text("应用尚未就绪，请等待初始化完成并检查诊断。"); return false }
        switching = true
        await pauseAll()
        // Waiting for active protocol calls prevents changing identity mid-commit.
        while !workers.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
        let connected = await engine.login(credential)
        if !connected { connectionError = engine.message }
        if connected {
            do { accounts = try KeychainStore.accounts(); credentialStorageAvailable = true }
            catch { credentialStorageAvailable = false; connectionError = error.localizedDescription }
        }
        // Failed authentication must keep its own error instead of triggering an
        // unrelated account-enumeration alert, particularly in unsigned tests.
        do { try await loadSettings() }
        catch { connectionError = error.localizedDescription; fatalStorage(error) }
        switching = false
        await applyNetworkSettings()
        await replayReceipts(); await automaticScan(); await pump()
        return connected && connectionError.isEmpty
    }
    func switchAccount(_ value: String) async {
        do {
            guard let credential = try KeychainStore.load(account: value) else { throw HarborError("LOGIN_REQUIRED") }
            if !(await connect(credential)) { notice = connectionError }
        } catch { notice = error.localizedDescription }
    }
    func logout() async {
        guard !switching && !updatingNetwork && !editingQueue && !engine.busy else { notice = HarborError("ACCOUNT_BUSY").localizedDescription; return }
        switching = true
        await pauseAll()
        while !workers.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
        await engine.logout()
        if !account.isEmpty { notice = engine.message }
        do { accounts = try KeychainStore.accounts(); try await loadSettings() } catch { notice = error.localizedDescription }
        switching = false
    }
    func enqueue(_ assets: [PHAsset], force: Bool = false, recreate: Bool = false, feedback: Bool = true, policy: BackupSettings? = nil, origin: BackupOrigin = .manual, batchID: String? = nil) async {
        guard initialized, !account.isEmpty, !storageFailed, !switching, let store else { notice = L10n.text("请先连接 Google 账号。"); return }
        guard !assets.isEmpty else { if feedback { notice = L10n.text("当前范围没有可备份的照片或视频，请检查范围和相册权限。") }; return }
        var snapshot = policy ?? settings
        snapshot.wifiOnly = settings.wifiOnly
        snapshot.strictLiveConfirmation = snapshot.strictLiveConfirmation ?? false
        // Batch creation: every enqueued asset becomes one BackupJob in
        // this batch (`batchID`); each job gets its own shared-core
        // task (with the batch id attached) once it reaches
        // `processRouted` — core tasks need exported resources, which
        // do not exist yet at enqueue time.
        let batch = batchID ?? UUID().uuidString
        let targetAccount = account
        guard !enqueueing, !recoveryRequired else {
            if feedback { notice = L10n.text("请先继续备份，或等待当前批次加入完成。") }; return
        }
        enqueueing = true; enqueueProcessed = 0; enqueueTotal = assets.count; stopEnqueue = false
        recovery.begin(account: targetAccount)
        defer {
            enqueueing = false
            if !storageFailed { recovery.finish(account: targetAccount) }
            if scanAgain && !scanning && !stopEnqueue {
                scanAgain = false
                Task { [weak self] in await self?.automaticScan() }
            }
        }
        let membership = snapshot.syncAlbums ? await library.membershipsAsync(for: Set(assets.map(\.localIdentifier))) : [:]
        var admission = QueueAdmissionIndex()
        for (offset, existing) in jobs.enumerated() {
            admission.remember(existing, account: targetAccount, origin: origin)
            if offset % QueueScaling.chunkSize == 0 { await Task.yield() }
        }
        var chunk: [BackupJob] = [], added = 0, cloudSkipped = 0
        do {
            for (offset, asset) in assets.enumerated() {
                guard account == targetAccount, !switching, !stopEnqueue, !Task.isCancelled, !storageFailed else { break }
                let isLocal = await LocalAvailabilityScanner.shared.isLocallyAvailable(asset)
                if !isLocal {
                    cloudSkipped += 1
                    if (offset + 1) % QueueScaling.chunkSize == 0 || offset == assets.count - 1 {
                        enqueueProcessed = offset + 1
                        await Task.yield()
                    }
                    continue
                }
                var job = BackupJob(account: targetAccount, assetID: asset.localIdentifier, assetRevision: PhotoLibrary.stamp(asset), settings: snapshot)
                job.isLive = asset.mediaSubtypes.contains(.photoLive)
                job.mediaKind = asset.mediaType == .video ? "video" : "photo"
                job.albumIDs = membership[asset.localIdentifier] ?? []
                job.forceUpload = false
                job.assetCreated = asset.creationDate; job.assetModified = asset.modificationDate
                job.origin = origin; job.batchID = batch
                if admission.accept(job, origin: origin, force: force, recreate: recreate) {
                    job.generation = 1; chunk.append(job)
                }
                if (offset + 1) % QueueScaling.chunkSize == 0 || offset == assets.count - 1 {
                    if !chunk.isEmpty {
                        try await store.saveJobs(chunk)
                        appendJobs(chunk); updateAssetStates(chunk)
                        added += chunk.count; chunk.removeAll(keepingCapacity: true)
                    }
                    enqueueProcessed = offset + 1
                    await Task.yield()
                }
            }
            // A stop/account change keeps only committed chunks, never a partial task.
            if feedback && added > 0 { queueNoticeCount = added; queueNoticeID = UUID(); notice = L10n.text("已加入备份队列。") }
            else if feedback && cloudSkipped > 0 && !stopEnqueue && !Task.isCancelled {
                notice = L10n.text("所选 {0} 项在 iCloud 未下载，请先前往「拉取 iCloud 原图到本地」。", [String(cloudSkipped)])
            }
            else if feedback && !stopEnqueue && !Task.isCancelled { notice = L10n.text("这些项目已有备份任务或已经完成，请到活动中查看或重试。") }
        } catch { fatalStorage(error) }
        await pump()
    }
    func automaticScan() async {
        guard initialized, !storageFailed, !recoveryRequired else { return }
        if scanning { scanAgain = true; return }
        guard !enqueueing else { scanAgain = true; return }
        scanning = true
        defer {
            scanning = false
            if scanAgain {
                scanAgain = false
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    await self?.automaticScan()
                }
            }
        }
        do { try await indexLibrary() } catch { fatalStorage(error); return }
        guard settings.automatic, settings.scopeConfirmed == true, !account.isEmpty, !switching else { return }
        await enqueue(await coreScopedAssets(library.scope(settings)), feedback: false, origin: .automatic)
    }
    /// Backup-scope assets filtered through the shared core's
    /// `evaluate_scope` (albums / date / type / size filters, one
    /// meaning on both ends). The local `PhotoLibrary.scope` result is
    /// the input; the core is the admission decision. When the core is
    /// unavailable or does not know the action yet, the local result
    /// stands. A core scope error excludes the asset — an unknown
    /// scope version never falls back to the full library. A scope
    /// with no restriction at all skips the per-asset calls: the core
    /// cannot exclude anything from an unrestricted scope.
    func coreScopedAssets(_ assets: [PHAsset]) async -> [PHAsset] {
        guard coreAdapter.available else { return [] }
        let scope = HarborCoreAdapter.scopeDictionary(for: settings)
        let restrictive = scope["mode"] as? String != "all" || scope["dateEnabled"] as? Bool == true
            || scope["ignoreSmallImages"] as? Bool == true
        guard restrictive else { return assets }
        // The core needs each asset's album memberships to judge
        // `advanced` scopes (an asset with no listed album is out of
        // scope); the local album filter above already ran, so this is
        // the core confirming the same admission.
        let memberships = await library.membershipsAsync(for: Set(assets.map(\.localIdentifier)))
        var included: [PHAsset] = []
        for asset in assets {
            var assetDict: [String: Any] = [
                "local_id": asset.localIdentifier,
                "media_kind": asset.mediaType == .video ? "video"
                    : asset.mediaSubtypes.contains(.photoLive) ? "live_photo" : "photo",
                "albums": memberships[asset.localIdentifier] ?? [],
            ]
            if let created = asset.creationDate ?? asset.modificationDate {
                assetDict["created_at"] = Int(created.timeIntervalSince1970)
            }
            if asset.mediaType == .video { assetDict["duration_seconds"] = asset.duration }
            // NOTE: explicit `.some(...)` patterns, not literal `true`/`false`:
            // Xcode 16.4's exhaustiveness checker does not count literal cases
            // as covering `.some` of a `Bool?` (Xcode 26 accepts both forms).
            switch await coreAdapter.evaluateScope(scope: scope, asset: assetDict) {
            case .some(true): included.append(asset)
            case .some(false): continue
            case nil: continue // An unavailable decision never widens the backup scope.
            }
            if included.count % QueueScaling.chunkSize == 0 { await Task.yield() }
        }
        return included
    }
    private func indexLibrary() async throws {
        guard let store, !library.refreshing else { return }
        var changed: [(String, AssetSnapshot)] = []
        let accessible = Set(library.assets.map(\.localIdentifier))
        for (offset, asset) in library.assets.enumerated() {
            if offset % QueueScaling.chunkSize == 0 { await Task.yield() }
            let stamp = PhotoLibrary.stamp(asset)
            if assetIndex[asset.localIdentifier]?.revision != stamp || assetIndex[asset.localIdentifier]?.accessible != true {
                let value = AssetSnapshot(id: asset.localIdentifier, revision: stamp, mediaType: asset.mediaType.rawValue, accessible: true)
                changed.append((value.id, value))
            }
        }
        for var value in assetIndex.values where value.accessible && !accessible.contains(value.id) {
            // This means inaccessible, not proof that the user deleted the photo.
            value.accessible = false; changed.append((value.id, value))
        }
        if !changed.isEmpty {
            try await store.saveBatch(changed, kind: "asset")
            for (id, value) in changed { assetIndex[id] = value }
        }
    }
    private func runnable(_ job: BackupJob) -> Bool {
        job.account == account && [.queued, .waiting, .confirming, .paired].contains(job.state) &&
        (job.retryAt == nil || job.retryAt! <= Date()) && !workers.contains(job.id)
    }
    private func monitorBudgets() async {
        let allowed = UIApplication.shared.applicationState == .active && network.connected && (!settings.wifiOnly || network.wifi)
        guard allowed else { cloudClocks = [:]; transferClocks = [:]; return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastBudgetSweep >= 5 else { return }
        lastBudgetSweep = now
        var changes: [String: BackupJob] = [:], expired = Set<Int>()
        var liveCloud = Set<String>(), liveTransfers = Set<String>()
        for var job in jobs where job.account == account && job.unfinished && ![.paused, .cancelled, .failed, .attention].contains(job.state) {
            if job.awaitingCloud {
                liveCloud.insert(job.id)
                var clock = cloudClocks[job.id] ?? BackupObservedClock()
                let delta = clock.tick(now: now, running: true); cloudClocks[job.id] = clock
                var budget = job.recovery ?? BackupRecoveryBudget()
                let seconds = (cloudSeconds[job.id] ?? budget.cloudSeconds) + delta
                cloudSeconds[job.id] = seconds
                let exceeded = seconds >= Double(resolvedExecutionPolicy.cloudMinutes * 60)
                if exceeded || Int(seconds / 60) > Int(budget.cloudSeconds / 60) {
                    budget.cloudSeconds = seconds; job.recovery = budget
                    if exceeded {
                        executionLeases[job.id]?.cancel("JOB_PAUSED")
                        job.state = .attention; job.lastAttemptError = job.error; job.error = "CLOUD_WAIT_LIMIT"; job.retryAt = nil
                    }
                    changes[job.id] = job
                }
            }
            guard job.state == .transferring,
                  let resource = job.resources.first(where: { $0.transportID != nil }), let id = resource.transportID else { continue }
            liveTransfers.insert(job.id)
            var clock = transferClocks[job.id] ?? BackupObservedClock()
            let delta = clock.tick(now: now, running: true); transferClocks[job.id] = clock
            var watch = transferWatches[job.id] ?? job.transferWatch ?? BackupTransferWatch(taskID: id, resourceID: resource.id, policy: resolvedExecutionPolicy)
            guard watch.taskID == id else { transferWatches[job.id] = nil; continue }
            let code = watch.tick(delta, size: resource.size); transferWatches[job.id] = watch
            if let code {
                expired.insert(id)
                if ProxyNodeHealth.isTransportFailure(code), ProxyManager.shared.preferences.enabled, (job.proxyPort ?? 0) > 0 {
                    job.proxyFailures = Array(Set((job.proxyFailures ?? []) + [job.proxyLastNode ?? ""]))
                    ProxyManager.shared.recordOutcome(node: job.proxyLastNode, errorCode: code, scope: job.proxyScope ?? "legacy")
                }
                for index in job.resources.indices where job.resources[index].transportID == id { job.resources[index].transportID = nil }
                job.transferWatch = nil; job.failureStage = "transfer_watchdog"
                job.retryFailure(code, policy: watch.policy)
                changes[job.id] = job
            } else if Int(watch.active / 60) > Int((job.transferWatch?.active ?? 0) / 60) {
                job.transferWatch = watch; changes[job.id] = job
            }
        }
        cloudClocks = cloudClocks.filter { liveCloud.contains($0.key) }; cloudSeconds = cloudSeconds.filter { liveCloud.contains($0.key) }
        transferClocks = transferClocks.filter { liveTransfers.contains($0.key) }; transferWatches = transferWatches.filter { liveTransfers.contains($0.key) }
        if !changes.isEmpty {
            // One bounded batch publication; do not rebuild large activity lists
            // once for every waiting task on every watchdog tick.
            do { try await persistBatch(Array(changes.values)) } catch { fatalStorage(error); return }
        }
        if !expired.isEmpty {
            for task in await transfer.tasks() where expired.contains(task.taskIdentifier) { task.cancel() }
        }
    }
    func pump() async {
        if pumping { pumpAgain = true; return }
        guard initialized, !account.isEmpty, engine.ready, !storageFailed, !switching, !updatingNetwork, !recoveryRequired, !editingQueue else { return }
        pumping = true
        defer {
            pumping = false
            if pumpAgain {
                pumpAgain = false
                Task { [weak self] in await Task.yield(); await self?.pump() }
            }
        }
        if jobs.contains(where: { $0.account == account && $0.unfinished && $0.state != .cancelled && $0.settings.wifiOnly != settings.wifiOnly }) {
            await applyNetworkSettings(); return
        }
        if Date().timeIntervalSince(lastStagingSweep) >= 30 {
            lastStagingSweep = Date(); await collectFinishedStaging()
        }
        guard !switching, !updatingNetwork, !storageFailed, !recoveryRequired else { return }
        let execution = await coreAdapter.dispatch(action: "resolve_execution", payload: ["overrides": settings.executionOverrides?.diagnostic as Any? ?? NSNull()])
        guard coreAdapter.available, execution["ok"] as? Bool == true, let policy = execution["policy"] as? [String: Int],
              let retries = policy["retries"], let query = policy["query_seconds"], let commitLimit = policy["commit_seconds"],
              let idle = policy["idle_seconds"], let file = policy["file_minutes"], let cloud = policy["cloud_minutes"] else {
            notice = L10n.text("共享核心暂不可用，请稍后重试。")
            return
        }
        resolvedExecutionPolicy = BackupExecutionPolicy(retries: retries, querySeconds: query, commitSeconds: commitLimit, idleSeconds: idle, fileMinutes: file, cloudMinutes: cloud)
        await monitorBudgets()
        refreshPipelineDevice()
        let device = pipelineDevice
        let decision = await coreAdapter.dispatch(action: "resolve_pipeline", payload: [
            "mode": (settings.pipelineMode ?? .automatic).rawValue,
            "limits": settings.pipelineOverrides?.diagnostic ?? [:],
            "device": ["profile": PipelineProfiles.profile(device), "memory_gb": device.memoryGB,
                "available_mb": Int(device.availableMemory / (1024 * 1024)), "processors": device.processors,
                "thermal": device.thermal, "low_power": device.lowPower, "memory_warning": device.memoryWarning,
                "free_disk_mb": Int(max(0, device.freeDisk) / (1024 * 1024))]])
        guard coreAdapter.available, decision["ok"] as? Bool == true, let values = decision["limits"] as? [String: Int],
              let preparation = values["preparation"], let lookup = values["lookup"], let upload = values["upload"],
              let commit = values["commit"], let confirmation = values["confirmation"], let buffer = values["buffer_mb"] else {
            notice = L10n.text("共享核心暂不可用，请稍后重试。")
            return
        }
        pipelineLimits = PipelineLimits(preparation: preparation, lookup: lookup, upload: upload, commit: commit, confirmation: confirmation, bufferMB: buffer)
        let limits = pipelineLimits
        let buffered = PipelineScheduler.bufferedBytes(jobs, account: account)
        bufferBudget.configure(limit: limits.bufferBytes, base: buffered)
        let now = ProcessInfo.processInfo.systemUptime
        uploadPlans = uploadPlans.filter {
            guard now - $0.value.created < 180, let value = lookupJob($0.key) else { return false }
            return value.account == account && value.unfinished && ![.paused, .cancelled, .failed, .attention].contains(value.state)
        }
        let selected = PipelineScheduler.select(jobs.lazy.filter { self.runnable($0) }.map {
            PipelineCandidate(id: $0.id, stage: PipelineScheduler.stage($0, hasPlan: self.uploadPlans[$0.id] != nil), created: $0.created)
        }, limits: limits, occupied: pipelineActivity(), bufferedBytes: buffered, readyPlans: uploadPlans.count)
        for candidate in selected {
            let id = candidate.id
            guard !switching, !updatingNetwork, !storageFailed, !recoveryRequired,
                  var job = lookupJob(id), runnable(job) else { continue }
            guard network.connected && (!job.settings.wifiOnly || network.wifi) else {
                if job.state != .waiting { job.state = .waiting; job.error = "WAITING_NETWORK"; try? await persist(job) }
                continue
            }
            workers.insert(id); workerStages[id] = candidate.stage
            let lease = BackupExecutionLease(stage: candidate.stage, policy: resolvedExecutionPolicy)
            executionLeases[id] = lease
            if candidate.stage == .preparation { bufferBudget.begin(id) }
            Task { [weak self] in
                guard let self else { return }
                let began = ProcessInfo.processInfo.systemUptime
                let watchdog = Task { [weak self] in
                    var previous = ProcessInfo.processInfo.systemUptime
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { break }
                        guard let self else { break }
                        let now = ProcessInfo.processInfo.systemUptime; let delta = now - previous; previous = now
                        if self.lookupJob(id)?.state == .paused || self.lookupJob(id)?.state == .cancelled || self.switching { lease.cancel("JOB_PAUSED") }
                        else if self.updatingNetwork || !self.network.connected || (self.settings.wifiOnly && !self.network.wifi) { lease.cancel("WAITING_NETWORK") }
                        else if UIApplication.shared.applicationState == .active { lease.tick(delta) }
                        if let code = lease.cancellation { self.exports[id]?.cancel(code) }
                    }
                }
                defer {
                    watchdog.cancel(); self.executionLeases.removeValue(forKey: id)
                    if candidate.stage == .preparation { self.bufferBudget.finish(id) }
                    self.workers.remove(id); self.workerStages.removeValue(forKey: id)
                    Task { await self.pump() }
                }
                guard var value = self.lookupJob(id), value.account == self.account, value.unfinished,
                      ![.paused, .cancelled].contains(value.state), !self.switching, !self.updatingNetwork else { return }
                value.pipelineStage = candidate.stage; value.retryAt = nil
                value.state = candidate.stage == .preparation ? .preparing : candidate.stage == .commit ? .committing : value.hasConfirmedPairs ? .paired : .confirming
                await BackupExecutionContext.$lease.withValue(lease) {
                    do { try await self.persist(value); await self.process(value) } catch { self.fatalStorage(error) }
                }
                if candidate.stage != .upload, var latest = self.lookupJob(id), latest.activityHidden != true {
                    var seconds = latest.pipelineSeconds ?? [:]
                    seconds[candidate.stage.rawValue, default: 0] += max(0, ProcessInfo.processInfo.systemUptime - began)
                    latest.pipelineSeconds = seconds
                    var budget = latest.recovery ?? BackupRecoveryBudget()
                    if !latest.awaitingCloud && !["STAGING_BUFFER_WAIT", "WAITING_NETWORK", "SOURCE_SETTLING"].contains(latest.error) && ![.paused, .cancelled].contains(latest.state) { budget.activeWithoutProgress += lease.checkpointSeconds }
                    if latest.unfinished && ![.paused, .cancelled, .attention].contains(latest.state) && budget.stalled(policy: lease.policy) {
                        latest.state = .attention; latest.error = "NO_PROGRESS_LIMIT"; latest.retryAt = nil
                    }
                    try? await self.persist(latest, recoveryBudget: budget)
                }
            }
        }
    }
    private func collectFinishedStaging() async {
        let tasks = await transfer.tasks()
        let referenced = Set(tasks.compactMap { $0.taskDescription?.components(separatedBy: ":").first })
        let receipts = (try? transfer.pendingReceipts()) ?? []
        var collected = 0
        for job in jobs where [.completed, .cancelled].contains(job.state) && !workers.contains(job.id) && !referenced.contains(job.id) && !collectedStaging.contains(job.id) {
            let directory = engine.home.appendingPathComponent("Staging/\(job.id)", isDirectory: true)
            try? FileManager.default.removeItem(at: directory)
            for resource in job.resources {
                if let path = resource.responsePath { try? FileManager.default.removeItem(atPath: path) }
                if let id = resource.transportID { try? FileManager.default.removeItem(at: engine.home.appendingPathComponent("Staging/response-\(id).bin")) }
            }
            for receipt in receipts where receipt.jobID == job.id {
                try? FileManager.default.removeItem(atPath: receipt.responsePath); transfer.acknowledge(receipt)
            }
            collectedStaging.insert(job.id)
            collected += 1
            if collected >= QueueScaling.chunkSize { break }
            await Task.yield()
        }
    }
    private func checkpoint(_ job: BackupJob) throws {
        try BackupExecutionContext.lease?.check()
        guard !recoveryRequired else { throw HarborError("JOB_PAUSED") }
        guard !switching, job.account == account else { throw HarborError("ACCOUNT_CHANGED") }
        guard let current = lookupJob(job.id), current.state != .paused, current.state != .cancelled else { throw HarborError("JOB_PAUSED") }
        guard !updatingNetwork, network.connected && (!settings.wifiOnly || network.wifi) else { throw HarborError("WAITING_NETWORK") }
    }
    private func payload(_ resource: MediaResource, account: String) -> [String: Any] {
        ["account": account, "sha1": resource.sha1, "sha256": resource.sha256, "size": resource.size]
    }
    private func process(_ initial: BackupJob) async {
        do {
            if workerStages[initial.id] == .preparation { await processRouted(initial); return }
            let sameScope = initial.proxyScope == ProxyManager.shared.routingScope
            let route = try await BackupRouteGuard.run(lease: BackupExecutionContext.lease) {
                try await ProxyManager.shared.route(override: initial.proxyFallback, failures: sameScope ? (initial.proxyFailures ?? []) : [], policy: initial.proxyPolicy, preferred: sameScope ? initial.proxyLastNode : nil)
            }
            try checkpoint(initial)
            var job = lookupJob(initial.id) ?? initial
            job.proxyPort = route.0; job.proxyLastNode = route.1; job.proxyScope = ProxyManager.shared.routingScope
            if !sameScope { job.proxyFailures = [] }
            try await persist(job)
            await ProxyContext.$port.withValue(route.0) { await processRouted(job) }
        } catch {
            guard var job = lookupJob(initial.id), job.state != .paused, job.state != .cancelled else { return }
            job.error = (error as? HarborError)?.code ?? "PROXY_UNAVAILABLE"
            job.failureStage = "proxy_route"; job.proxyFailures = []
            if job.error == "JOB_PAUSED" || job.error == "ACCOUNT_CHANGED" { return }
            if job.error == "WAITING_NETWORK" { job.state = .waiting; job.retryAt = nil }
            else { job.retryFailure(job.error, policy: BackupExecutionContext.lease?.policy ?? resolvedExecutionPolicy) }
            try? await persist(job, recoveryBudget: job.recovery)
        }
    }
    func setProxyPolicy(_ id: String, policy: ProxyPolicy?) async {
        guard let existing = lookupJob(id), existing.account == account, existing.unfinished else { return }
        let continueAfter = existing.state.active || [.waiting, .queued].contains(existing.state)
        await pause(id); await transfer.cancel(jobID: id)
        guard var job = lookupJob(id) else { return }
        for index in job.resources.indices { job.resources[index].transportID = nil }
        job.proxyPolicy = policy; job.proxyFallback = nil; job.proxyFailures = []; job.retryAt = nil
        try? await persist(job)
        if continueAfter { await resume(id) }
    }
    private func processRouted(_ initial: BackupJob) async {
        var job = initial
        var stage = "preparation"
        var committingResourceID: String?
        var confirmationBegan: TimeInterval?
        defer { exports.removeValue(forKey: job.id) }
        do {
            try checkpoint(job)
            if job.repairStaging == true {
                stage = "staging_recovery"
                job.state = .preparing; job.failureStage = stage; try await persist(job)
                job = try await recoverStaging(job)
                try await handoff(.lookup, jobID: job.id)
            }
            if workerStages[job.id] == .upload { stage = "transfer_creation"; try await uploadPrepared(job); return }
            let directory = engine.home.appendingPathComponent("Staging/\(job.id)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if job.resources.isEmpty {
                job.state = .preparing; job.error = ""; job.failureStage = nil; try await persist(job)
                do {
                try checkpoint(job)
                stage = "source_stability"
                guard job.canRefreshSource else { throw HarborError("SOURCE_SNAPSHOT_LOCKED") }
                job.error = "SOURCE_SETTLING"; job.failureStage = stage; try await persist(job)
                let asset = try await stableSource(for: job)
                try checkpoint(job)
                try job.refreshSource(revision: PhotoLibrary.stamp(asset), live: asset.mediaSubtypes.contains(.photoLive),
                                      created: asset.creationDate, modified: asset.modificationDate)
                job.error = ""; job.failureStage = nil; try await persist(job)
                try checkpoint(job)
                if job.isLive && job.settings.live != .motion && !applePairAvailable { throw HarborError("PAIR_PROTOCOL_UNVERIFIED") }
                let exportSignature = PhotoLibrary.preparationStamp(asset)
                // Only an unreferenced preparation directory is discarded, never a transfer file.
                try? FileManager.default.removeItem(at: directory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let free = (try FileManager.default.attributesOfFileSystem(forPath: directory.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
                guard free > 64 * 1024 * 1024 else { throw HarborError("DISK_FULL") }
                let control = ExportControl(wifiOnly: job.settings.wifiOnly, budget: bufferBudget, jobID: job.id); exports[job.id] = control
                stage = "export"
                job.sources = try await ResourceExporter.export(assetID: job.assetID, settings: job.settings, directory: directory, control: control)
                if let code = control.failure { throw HarborError(code) }
                try checkpoint(job)
                guard let latest = PHAsset.fetchAssets(withLocalIdentifiers: [job.assetID], options: nil).firstObject else { throw HarborError("PHOTO_PERMISSION") }
                guard PhotoLibrary.preparationStamp(latest) == exportSignature else {
                    // Nothing has been uploaded: discard only this preparation
                    // and retry from a fresh snapshot, never mix Live versions.
                    try? FileManager.default.removeItem(at: directory)
                    throw HarborError("SOURCE_SETTLING")
                }
                job.sourceWaits = 0
                if job.isLive {
                    if job.settings.live == .motion {
                        stage = "motion_package"
                        job.resources = try await MotionPhoto.package(job.sources, directory: directory)
                    } else {
                        stage = "pair_export"
                        job.resources = job.sources
                        job.livePairs = try LivePairRecord.make(job.resources)
                        job.assetCreated = asset.creationDate; job.assetModified = asset.modificationDate
                    }
                } else { job.resources = job.sources }
                // Video / paired-video resources carry the source
                // asset's duration into the core asset
                // (`duration_seconds`); stills leave it nil.
                if asset.mediaType == .video || asset.mediaSubtypes.contains(.photoLive) {
                    for index in job.resources.indices where job.resources[index].role.contains("video") || job.resources[index].role.contains("pairedVideo") {
                        job.resources[index].durationSeconds = asset.duration
                    }
                }
                try checkpoint(job)
                try await persist(job)
                } catch { throw error }
                try await handoff(.lookup, jobID: job.id)
            }
            if job.priorResourceKeys == nil {
                // Resource reuse is decided by the core: candidates from
                // local history are filtered through `decide_prepare`
                // (`remote_key` hit = `content_exists`, skip upload).
                // No core, no reuse keys — the job then fails at
                // `ensureTask` below instead of guessing locally.
                job.priorResourceKeys = await ResourceReuse.confirmedReuseKeys(for: job, history: jobs, adapter: coreAdapter) ?? [:]
                try await persist(job)
            }
            if job.isLive && job.settings.live != .motion {
                stage = "pair_commit"
                if !job.hasConfirmedPairs {
                    // One core task per media item: the Live Photo's
                    // photo + paired video share it (media_kind
                    // `live_photo`). A missing core task fails the job
                    // with a retryable error — there is no path that
                    // pairs resources without the core.
                    guard await coreAdapter.ensureTask(job: job) != nil else { throw HarborError("ENGINE_ERROR") }
                    guard let finished = try await processApplePairs(job, directory: directory) else { return }
                    job = finished
                }
                if job.hasConfirmedPairs { job.pairedAt = job.pairedAt ?? Date() }
            } else {
                // Single unified upload path. The core owns every
                // decision (create_task / decide_prepare / transitions);
                // this branch only moves the bytes through the native
                // transport and background URLSession. Video, Motion
                // Photo and ordinary photos all flow here, one core
                // task per job, resources decided one by one.
                for index in job.resources.indices where !job.resources[index].confirmed {
                    try checkpoint(job)
                    let resource = job.resources[index]
                    var request = payload(resource, account: job.account)
                    // The core task is mandatory: a nil result means
                    // the core is unavailable or the asset is invalid,
                    // and the job fails retryably (ENGINE_ERROR)
                    // instead of uploading without the core.
                    guard await coreAdapter.ensureTask(job: job, resource: resource) != nil else { throw HarborError("ENGINE_ERROR") }
                    // After an uncertain commit, query first; never label a submitted key confirmed.
                    if resource.submitted {
                        try await handoff(.confirmation, jobID: job.id)
                        stage = "confirmation"
                        job.state = .confirming; try await persist(job)
                        let result = try await engine.invoke("confirm_resource", request)
                        try checkpoint(job)
                        guard result["confirmed"] as? Bool == true else { throw HarborError("REMOTE_NOT_VISIBLE") }
                        job.resources[index].confirmed = true
                        job.resources[index].remoteKey = result["remote_key"] as? String ?? ""
                        // Cloud-confirmation result: the timestamp is the
                        // per-item cleanup evidence (see decide_cleanup).
                        job.lastConfirmationAt = Date()
                        _ = await coreAdapter.transition(jobID: job.id, to: "confirming",
                                                       remoteKey: job.resources[index].remoteKey)
                        try await persist(job); continue
                    }
                    stage = "source_read"
                    guard FileManager.default.fileExists(atPath: resource.path) else { throw HarborError("SOURCE_FILE_MISSING") }
                    let digest = try await ResourceExporter.hashAsync(URL(fileURLWithPath: resource.path))
                    guard digest.1 == resource.sha256, digest.2 == resource.size else { throw HarborError("SOURCE_CHANGED") }
                    try checkpoint(job)
                    if let response = resource.responsePath {
                        stage = "commit_response"
                        try await handoff(.commit, jobID: job.id)
                        committingResourceID = resource.id
                        job.state = .committing; job.resources[index].submitted = true
                        try await persist(job)
                        request["response_path"] = response; request["name"] = resource.name; request["quality"] = job.settings.quality.rawValue
                        let result = try await engine.invoke("commit_resource", request)
                        try checkpoint(job)
                        job.resources[index].remoteKey = result["remote_key"] as? String ?? ""
                        _ = await coreAdapter.transition(jobID: job.id, to: "submitting",
                                                       remoteKey: job.resources[index].remoteKey)
                        try await persist(job)
                        try await handoff(.confirmation, jobID: job.id)
                        stage = "confirmation"
                        let confirmation = try await engine.invoke("confirm_resource", request)
                        try checkpoint(job)
                        guard confirmation["confirmed"] as? Bool == true else { throw HarborError("REMOTE_NOT_VISIBLE") }
                        job.resources[index].remoteKey = confirmation["remote_key"] as? String ?? ""
                        job.resources[index].confirmed = true
                        job.lastConfirmationAt = Date()
                        _ = await coreAdapter.transition(jobID: job.id, to: "confirming",
                                                       remoteKey: job.resources[index].remoteKey)
                        try await persist(job)
                    } else {
                        stage = "prepare_upload"
                        job.state = .confirming; job.failureStage = stage; try await persist(job)
                        // Older task snapshots may contain forceUpload=true.
                        // Every ordinary retry now honors remote deduplication.
                        request["force"] = false
                        if job.priorResourceKeys?[resource.id] != nil && job.allowMissingPriorUpload != true {
                            let prior = try await engine.invoke("confirm_resource", request)
                            try checkpoint(job)
                            guard prior["confirmed"] as? Bool == true,
                                  let key = prior["remote_key"] as? String, !key.isEmpty else { throw HarborError("PREVIOUS_BACKUP_NOT_VISIBLE") }
                            job.resources[index].remoteKey = key; job.resources[index].confirmed = true
                            job.lastConfirmationAt = Date()
                            if await coreAdapter.decidePrepare(job: job, resource: resource, remoteKey: key) == true {
                                _ = await coreAdapter.transition(jobID: job.id, to: "dedup_hit", remoteKey: key)
                            }
                            job.resources[index].reused = true; try await persist(job); continue
                        }
                        try await handoff(.lookup, jobID: job.id)
                        let plan = try await engine.invoke("prepare_upload", request)
                        try checkpoint(job)
                        if plan["exists"] as? Bool == true {
                            job.resources[index].reused = true
                            job.resources[index].remoteKey = plan["remote_key"] as? String ?? ""
                            job.resources[index].confirmed = true
                            job.lastConfirmationAt = Date()
                            let key = job.resources[index].remoteKey
                            if await coreAdapter.decidePrepare(job: job, resource: resource,
                                                             remoteKey: key.isEmpty ? nil : key) == true {
                                _ = await coreAdapter.transition(jobID: job.id, to: "dedup_hit", remoteKey: key)
                            }
                            try await persist(job)
                        } else {
                            // The lookup already decided: no remote copy.
                            // Record the decision, then upload.
                            _ = await coreAdapter.decidePrepare(job: job, resource: resource, remoteKey: nil)
                            _ = await coreAdapter.transition(jobID: job.id, to: "uploading")
                            try await queueUpload(job, resource: resource, plan: plan)
                            return
                        }
                    }
                }
            }
            try checkpoint(job)
            if job.settings.requiresStrictConfirmation && job.confirmationOnly && !initial.confirmationOnly {
                job.state = job.hasConfirmedPairs ? .paired : .confirming
                job.pipelineStage = .confirmation
                if job.hasConfirmedPairs { job.pairedAt = job.pairedAt ?? Date() }
                job.error = ""; job.retryAt = nil; job.failureStage = "confirmation"; try await persist(job)
                return // All Live strategies release the upload lane before library queries.
            }
            if job.isLive && job.settings.requiresStrictConfirmation {
                try await handoff(.confirmation, jobID: job.id)
                stage = "confirmation"
                job.beginConfirmation(); confirmationBegan = ProcessInfo.processInfo.systemUptime; try await persist(job)
                // Older jobs may retain the commit RPC's key rather than the
                // hash lookup's canonical key. Refresh every version without
                // retransmitting, including resources already marked confirmed.
                if job.settings.live == .motion {
                    for index in job.resources.indices where !job.resources[index].confirmed || job.resources[index].remoteKey.isEmpty {
                        let result = try await engine.invoke("confirm_resource", payload(job.resources[index], account: job.account))
                        try checkpoint(job)
                        guard result["confirmed"] as? Bool == true,
                              let key = result["remote_key"] as? String, !key.isEmpty else { throw HarborError("REMOTE_NOT_VISIBLE") }
                        job.resources[index].remoteKey = key
                        job.resources[index].confirmed = true
                    }
                }
                try await persist(job)
                let dynamic = try await engine.invoke("motion_status", ["account": job.account, "keys": job.resources.map(\.remoteKey)])
                try checkpoint(job)
                job.lastConfirmationSeconds = max(0, ProcessInfo.processInfo.systemUptime - confirmationBegan!)
                try await persist(job)
                guard dynamic["recognized"] as? Bool == true else { throw HarborError(dynamic["reason"] as? String ?? "REMOTE_MOTION_PENDING") }
            }
            guard job.standardConfirmationPassed else { throw HarborError("REMOTE_NOT_VISIBLE") }
            job.verificationLevel = job.isLive && job.settings.requiresStrictConfirmation ? "strict" : "standard"
            if job.settings.syncAlbums && !job.albumIDs.isEmpty {
                job.albumsPending = true; try await persist(job)
                try await synchronizeAlbums(job)
                try checkpoint(job); job.albumsPending = false
            }
            // Unified core: only a cloud-confirmed job may become done in
            // the core, and only then is the official-cleanup guidance
            // eligibility decided from the per-item confirmation
            // evidence recorded above (`lastConfirmationAt`). The native
            // confirmation check stays authoritative; a core failure
            // changes nothing here.
            if coreAdapter.isCoreJob(job) {
                if let resource = job.resources.first {
                    _ = await coreAdapter.ensureTask(job: job, resource: resource)
                }
                guard await coreAdapter.finishJob(job) else { throw HarborError("ENGINE_ERROR") }
                job.cleanupEligible = await coreAdapter.decideCleanupEligibility(job: job)
            }
            job.state = .completed; job.completedAt = Date(); job.progress = 1; job.error = ""; job.retryAt = nil
            if (job.proxyPort ?? -1) > 0 { ProxyManager.shared.recordOutcome(node: job.proxyLastNode, errorCode: nil, scope: job.proxyScope ?? "legacy") }
            try await persist(job)
            try? FileManager.default.removeItem(at: directory)
        } catch {
            if error is PipelineBoundary { return }
            guard let current = lookupJob(job.id), current.state != .paused, current.state != .cancelled else { return }
            if stage == "pair_commit" && job.isLive && job.settings.live != .motion && !current.resources.isEmpty { stage = current.failureStage ?? stage }
            job = current
            if let confirmationBegan { job.lastConfirmationSeconds = max(0, ProcessInfo.processInfo.systemUptime - confirmationBegan) }
            let code = (error as? HarborError)?.code ?? ((error as NSError).domain == NSCocoaErrorDomain ? "FILE_ACCESS" : "ENGINE_ERROR")
            if workerStages[job.id] == .preparation && job.resources.isEmpty {
                // No manifest or transport references an interrupted export.
                // Do not leave partial prefetch files outside the byte budget.
                try? FileManager.default.removeItem(at: engine.home.appendingPathComponent("Staging/\(job.id)", isDirectory: true))
            }
            if ProxyNodeHealth.isTransportFailure(code), ProxyManager.shared.preferences.enabled, workerStages[job.id] != .preparation {
                job.proxyFailures = Array(Set((job.proxyFailures ?? []) + [job.proxyLastNode ?? ""]))
                if network.connected && (job.proxyPort ?? -1) > 0 { ProxyManager.shared.recordOutcome(node: job.proxyLastNode, errorCode: code, scope: job.proxyScope ?? "legacy") }
            }
            if code == "ACCOUNT_CHANGED" || code == "JOB_PAUSED" { return }
            // These response errors are guaranteed to occur before gpmc's
            // commit RPC, so a retry must not get stuck querying an unsent commit.
            job.recordFailure(code, stage: stage, committingResourceID: committingResourceID)
            job.attempts += 1
            let system = error as NSError
            job.failureSystemCode = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSURLErrorDomain, "PHPhotosErrorDomain"].contains(system.domain) ? "\(system.domain):\(system.code)" : nil
            if code == "STAGING_BUFFER_WAIT" { job.state = .waiting; job.retryAt = Date(timeIntervalSinceNow: 5); job.attempts = max(0, job.attempts - 1) }
            else if code == "SOURCE_SETTLING" {
                job.waitForSource()
            }
            else if code == "WAITING_NETWORK" { job.state = .waiting; job.retryAt = nil; job.attempts = max(0, job.attempts - 1) }
            else if (code.hasPrefix("REMOTE_MOTION_") && code != "REMOTE_MOTION_TRASHED") || code == "PAIR_CONFIRMATION_PENDING" {
                job.waitForConfirmation()
            }
            else if code == "REMOTE_NOT_VISIBLE" { job.waitForConfirmation() }
            else if ["NETWORK_ERROR", "UPLOAD_EXPIRED", "PREVIOUS_BACKUP_NOT_VISIBLE", "STAGE_TIMEOUT", "NO_PROGRESS_TIMEOUT", "PROXY_UNAVAILABLE"].contains(code) {
                job.retryFailure(code, policy: BackupExecutionContext.lease?.policy ?? resolvedExecutionPolicy)
            } else { job.state = ["PAIR_PROTOCOL_UNVERIFIED", "PAIR_COMMIT_REJECTED", "SOURCE_CHANGED", "SOURCE_RECOVERY_MISMATCH", "SOURCE_SNAPSHOT_LOCKED", "PHOTO_PERMISSION", "LOGIN_REQUIRED"].contains(code) ? .attention : .failed }
            // Unified core: mirror the failure / pause / network outcome.
            // Best effort; an illegal core edge changes nothing.
            if coreAdapter.isCoreJob(job) { await coreAdapter.mirrorNativeState(job) }
            try? await persist(job, recoveryBudget: job.recovery)
        }
    }
    private func stableSource(for job: BackupJob) async throws -> PHAsset {
        try await SourceStabilityProbe.wait(read: {
            try checkpoint(job)
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [job.assetID], options: nil).firstObject else { throw HarborError("PHOTO_PERMISSION") }
            return (asset, PhotoLibrary.preparationStamp(asset))
        }, pause: { try await Task.sleep(for: .seconds(1)) })
    }
    /// Returns nil when a native file transfer has been scheduled. Both routes
    /// keep opaque response files and a durable commit fence across relaunches.
    private func processApplePairs(_ initial: BackupJob, directory: URL) async throws -> BackupJob? {
        var job = initial
        if job.livePairs == nil { job.livePairs = try LivePairRecord.make(job.resources); try await persist(job) }
        for pairIndex in (job.livePairs ?? []).indices {
            try checkpoint(job)
            guard let pair = job.livePairs?[pairIndex],
                  let photoIndex = job.resources.firstIndex(where: { $0.id == pair.photoID }),
                  let videoIndex = job.resources.firstIndex(where: { $0.id == pair.videoID }) else { throw HarborError("LIVE_PAIR_MISSING") }
            // Keep the durable, resource-bound checkpoint. Querying a completed
            // original on every handoff can otherwise block the edited version.
            if pair.isConfirmed(in: job.resources) { continue }
            func pairPayload(_ job: BackupJob) -> [String: Any] {
                var photo = payload(job.resources[photoIndex], account: job.account)
                var video = payload(job.resources[videoIndex], account: job.account)
                photo["name"] = job.resources[photoIndex].name; photo["response_path"] = job.resources[photoIndex].responsePath
                video["name"] = job.resources[videoIndex].name; video["response_path"] = job.resources[videoIndex].responsePath
                return ["account": job.account, "photo": photo, "video": video,
                        "quality": job.settings.quality.rawValue, "route": job.livePairs?[pairIndex].route ?? "",
                        "created_at": Int64((job.assetCreated ?? job.created).timeIntervalSince1970),
                        "modified_at": Int64((job.assetModified ?? job.assetCreated ?? job.created).timeIntervalSince1970)]
            }
            job.failureStage = "pair_lookup"; job.state = .confirming; try await persist(job)
            let presence = try await engine.invoke("confirm_pair", pairPayload(job))
            try checkpoint(job)
            if presence["confirmed"] as? Bool == true, let key = presence["remote_key"] as? String, !key.isEmpty {
                job.livePairs?[pairIndex].confirmed = true; job.livePairs?[pairIndex].remoteKey = key
                for index in [photoIndex, videoIndex] {
                    if !pair.submitted && job.resources[index].responsePath == nil && !job.resources[index].submitted {
                        job.resources[index].reused = true
                    }
                    job.resources[index].confirmed = true; job.resources[index].remoteKey = key
                }
                // One media item: the pair's cloud confirmation is the
                // core task's confirmation, for both resources at once.
                job.lastConfirmationAt = Date()
                _ = await coreAdapter.transition(jobID: job.id, to: "confirming", remoteKey: key)
                try await persist(job); continue
            }
            // A timeout/termination after submission cannot authorize another
            // commit. Retry here means query-only until association is visible.
            if pair.queryOnly { throw HarborError("PAIR_CONFIRMATION_PENDING") }
            if job.allowMissingPriorUpload != true &&
                (job.priorResourceKeys?[job.resources[videoIndex].id] != nil ||
                 (job.priorResourceKeys?[job.resources[photoIndex].id] != nil && (presence["photo_key"] as? String ?? "").isEmpty)) {
                throw HarborError("PREVIOUS_BACKUP_NOT_VISIBLE")
            }
            if job.livePairs?[pairIndex].route == nil {
                let photoExists = !(presence["photo_key"] as? String ?? "").isEmpty
                job.livePairs?[pairIndex].route = photoExists || job.settings.live == .appleReconcile ? "reconcile" : "joint"
                try await persist(job)
            }
            if job.livePairs?[pairIndex].route == "reconcile" {
                let existing = presence["photo_key"] as? String ?? ""
                if !existing.isEmpty {
                    job.resources[photoIndex].remoteKey = existing
                    if !job.resources[photoIndex].submitted && job.resources[photoIndex].responsePath == nil { job.resources[photoIndex].reused = true }
                    try await persist(job)
                } else {
                    if job.resources[photoIndex].submitted {
                        let visible = try await engine.invoke("confirm_resource", payload(job.resources[photoIndex], account: job.account))
                        try checkpoint(job)
                        guard visible["confirmed"] as? Bool == true, let key = visible["remote_key"] as? String, !key.isEmpty else { throw HarborError("REMOTE_NOT_VISIBLE") }
                        job.resources[photoIndex].remoteKey = key; try await persist(job)
                    }
                    if job.resources[photoIndex].responsePath == nil {
                        try await launchPairTransfer(job, index: photoIndex, directory: directory); return nil
                    }
                    if !job.resources[photoIndex].submitted {
                    var request = payload(job.resources[photoIndex], account: job.account)
                    request["name"] = job.resources[photoIndex].name
                    request["response_path"] = job.resources[photoIndex].responsePath
                    request["quality"] = job.settings.quality.rawValue
                    try await verifyPairSource(job.resources[photoIndex])
                    try checkpoint(job)
                    job.failureStage = "pair_photo_commit"; job.state = .committing
                    try await handoff(.commit, jobID: job.id)
                    job.resources[photoIndex].submitted = true; try await persist(job)
                    do { try checkpoint(job) }
                    catch {
                        if var latest = lookupJob(job.id) { latest.resources[photoIndex].submitted = false; try await persist(latest) }
                        throw error
                    }
                    do { _ = try await engine.invoke("commit_pair_photo", request) }
                    catch {
                        if (error as? HarborError)?.code.hasPrefix("UPLOAD_RESPONSE_") == true,
                           var latest = lookupJob(job.id) {
                            latest.resources[photoIndex].submitted = false; latest.resources[photoIndex].responsePath = nil
                            try await persist(latest)
                        }
                        throw error
                    }
                    try checkpoint(job)
                    try await handoff(.confirmation, jobID: job.id)
                    let visible = try await engine.invoke("confirm_resource", payload(job.resources[photoIndex], account: job.account))
                    try checkpoint(job)
                    guard visible["confirmed"] as? Bool == true else { throw HarborError("REMOTE_NOT_VISIBLE") }
                    job.resources[photoIndex].remoteKey = visible["remote_key"] as? String ?? ""
                    try await persist(job)
                    }
                }
            }
            let required = job.livePairs?[pairIndex].route == "joint" ? [photoIndex, videoIndex] : [videoIndex]
            for index in required where job.resources[index].responsePath == nil {
                try await launchPairTransfer(job, index: index, directory: directory); return nil
            }
            for index in [photoIndex, videoIndex] { try await verifyPairSource(job.resources[index]); try checkpoint(job) }
            try checkpoint(job)
            job.failureStage = "pair_commit"; job.state = .committing
            try await handoff(.commit, jobID: job.id)
            job.livePairs?[pairIndex].submitted = true
            try await persist(job)
            do { try checkpoint(job) }
            catch {
                if var latest = lookupJob(job.id) { latest.livePairs?[pairIndex].submitted = false; try await persist(latest) }
                throw error
            }
            do {
                let result = try await engine.invoke("pair_apple", pairPayload(job))
                try checkpoint(job)
                job.livePairs?[pairIndex].remoteKey = result["remote_key"] as? String ?? ""
                // Joint submission: the pair is submitted as one media
                // item; the core task walks to `submitting`.
                _ = await coreAdapter.transition(jobID: job.id, to: "submitting",
                                               remoteKey: job.livePairs?[pairIndex].remoteKey)
                job.failureStage = "pair_confirmation"; job.state = .confirming; try await persist(job)
            } catch {
                let code = (error as? HarborError)?.code ?? "ENGINE_ERROR"
                if code.hasPrefix("UPLOAD_RESPONSE_") || code == "PAIR_COMMIT_REJECTED" || code.hasPrefix("INVALID_PAIR_") {
                    job.livePairs?[pairIndex].submitted = false
                    if code.hasPrefix("UPLOAD_RESPONSE_") {
                        for index in required { job.resources[index].responsePath = nil }
                    }
                    // Only a guaranteed pre-acceptance rejection clears the fence.
                    // Never overwrite a pause/cancel that arrived during the RPC.
                    if var latest = lookupJob(job.id) {
                        latest.livePairs?[pairIndex].submitted = false
                        if code.hasPrefix("UPLOAD_RESPONSE_") { for index in required { latest.resources[index].responsePath = nil } }
                        try await persist(latest)
                    }
                }
                throw error
            }
            try await handoff(.confirmation, jobID: job.id)
            let linked = try await engine.invoke("confirm_pair", pairPayload(job))
            try checkpoint(job)
            guard linked["confirmed"] as? Bool == true, let key = linked["remote_key"] as? String, !key.isEmpty else { throw HarborError("PAIR_CONFIRMATION_PENDING") }
            job.livePairs?[pairIndex].confirmed = true; job.livePairs?[pairIndex].remoteKey = key
            for index in [photoIndex, videoIndex] { job.resources[index].confirmed = true; job.resources[index].remoteKey = key }
            job.lastConfirmationAt = Date()
            _ = await coreAdapter.transition(jobID: job.id, to: "confirming", remoteKey: key)
            try await persist(job)
        }
        return job
    }
    private func verifyPairSource(_ resource: MediaResource) async throws {
        guard FileManager.default.fileExists(atPath: resource.path) else { throw HarborError("SOURCE_FILE_MISSING") }
        let digest = try await ResourceExporter.hashAsync(URL(fileURLWithPath: resource.path))
        guard digest.0 == resource.sha1, digest.1 == resource.sha256, digest.2 == resource.size else { throw HarborError("SOURCE_CHANGED") }
    }
    private func recoverStaging(_ initial: BackupJob) async throws -> BackupJob {
        var job = initial
        let ids = job.localRecoveryIDs
        var missing = Set<String>()
        for index in job.resources.indices where ids.contains(job.resources[index].id) {
            try checkpoint(job)
            let resource = job.resources[index]
            let original = URL(fileURLWithPath: resource.path)
            let candidate = FileManager.default.fileExists(atPath: original.path) ? original :
                StagingRecovery.candidate(resource.path, home: engine.home, jobID: job.id)
            if let candidate, FileManager.default.fileExists(atPath: candidate.path) {
                let digest = try await ResourceExporter.hashAsync(candidate)
                if digest.0 == resource.sha1 && digest.1 == resource.sha256 && digest.2 == resource.size {
                    job.resources[index].path = candidate.path; continue
                }
            }
            missing.insert(resource.id)
        }
        if !missing.isEmpty {
            // Export separately. Never remove files still owned by a transport,
            // receipt, or an uncertain submission in the existing manifest.
            let directory = engine.home.appendingPathComponent("Staging/\(job.id)/recovery-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var adopted = false
            defer { if !adopted { try? FileManager.default.removeItem(at: directory) } }
            let free = (try FileManager.default.attributesOfFileSystem(forPath: directory.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            guard free > 64 * 1024 * 1024 else { throw HarborError("DISK_FULL") }
            let control = ExportControl(wifiOnly: job.settings.wifiOnly, budget: bufferBudget, jobID: job.id)
            exports[job.id] = control
            let sources = try await ResourceExporter.export(assetID: job.assetID, settings: job.settings, directory: directory, control: control)
            if let failure = control.failure { throw HarborError(failure) }
            var candidates = sources
            if job.isLive && job.settings.live == .motion { candidates = try await MotionPhoto.package(sources, directory: directory) }
            job = try StagingRecovery.reconnect(job, ids: missing, candidates: candidates)
            try checkpoint(job)
            job.repairStaging = false
            try await persist(job)
            adopted = true
        } else {
            try checkpoint(job)
            job.repairStaging = false
            try await persist(job)
        }
        return job
    }
    private func launchPairTransfer(_ initial: BackupJob, index: Int, directory: URL) async throws {
        var job = initial
        try checkpoint(job)
        let resource = job.resources[index]
        try await verifyPairSource(resource)
        try checkpoint(job)
        job.failureStage = "pair_transfer"; try await persist(job)
        try await handoff(.lookup, jobID: job.id)
        let plan = try await engine.invoke("prepare_pair_component", payload(resource, account: job.account))
        try checkpoint(job)
        // The paired component uploads through the native background
        // transfer; the core task walks to `uploading` for the pair,
        // and the lookup decision is recorded via `decide_prepare`
        // (a remote-key hit means the component already exists).
        _ = await coreAdapter.decidePrepare(job: job, resource: resource,
                                           remoteKey: plan["remote_key"] as? String)
        _ = await coreAdapter.transition(jobID: job.id, to: "uploading")
        try await queueUpload(job, resource: resource, plan: plan)
    }
    private func synchronizeAlbums(_ job: BackupJob) async throws {
        guard let store else { throw HarborError("DATABASE_ERROR") }
        await albumGate.acquire()
        do {
        let keys = Array(Set(job.resources.map(\.remoteKey))).sorted()
        for local in job.albumIDs {
            try checkpoint(job)
            if let map = mappings.first(where: { $0.account == job.account && $0.localID == local }) {
                _ = try await engine.invoke("add_to_album", ["account": job.account, "remote_key": map.remoteID, "keys": keys])
            } else {
                guard let album = library.albums.first(where: { $0.id == local }) else { throw HarborError("ALBUM_UNAVAILABLE") }
                let response = try await engine.invoke("create_album", ["account": job.account, "title": album.title, "keys": keys])
                guard let key = response["remote_key"] as? String else { throw HarborError("INVALID_RESPONSE") }
                let map = AlbumMapping(account: job.account, localID: local, remoteID: key)
                try await store.save(map, kind: "album", id: job.account + ":" + local); mappings.append(map)
            }
        }
        } catch { await albumGate.release(); throw error }
        await albumGate.release()
    }
    private func replayReceipts() async {
        do { for receipt in try transfer.pendingReceipts() { await receive(receipt) } }
        catch { notice = error.localizedDescription }
    }
    private func receive(_ receipt: TransferReceipt) async {
        rateTracker.finish(receipt.id)
        guard initialized, !switching, !updatingNetwork else { return }
        guard var job = lookupJob(receipt.jobID) else { transfer.acknowledge(receipt); return }
        guard job.account == account else { return }
        guard let index = job.resources.firstIndex(where: { $0.id == receipt.resourceID }), job.resources[index].transportID == receipt.id else {
            try? FileManager.default.removeItem(atPath: receipt.responsePath)
            transfer.acknowledge(receipt); return
        }
        do {
            let paused = job.state == .paused
            let attemptPolicy = job.transferWatch?.policy ?? resolvedExecutionPolicy
            if job.state == .cancelled {
                try? FileManager.default.removeItem(atPath: receipt.responsePath)
                transfer.acknowledge(receipt); return
            }
            job.resources[index].transportID = nil
            job.transferWatch = nil; transferWatches.removeValue(forKey: job.id); transferClocks.removeValue(forKey: job.id)
            if let began = job.transferStartedAt {
                var seconds = job.pipelineSeconds ?? [:]
                seconds[PipelineStage.upload.rawValue, default: 0] += max(0, Date().timeIntervalSince(began))
                job.pipelineSeconds = seconds; job.transferStartedAt = nil
            }
            if receipt.error.isEmpty {
                if (job.proxyPort ?? -1) > 0 { ProxyManager.shared.recordOutcome(node: job.proxyLastNode, errorCode: nil, scope: job.proxyScope ?? "legacy") }
                job.resources[index].responsePath = receipt.responsePath
                job.state = paused ? .paused : .queued; job.error = ""; job.retryAt = nil
            } else {
                job.state = paused ? .paused : .waiting; job.error = receipt.error
                if receipt.error == "NETWORK_ERROR", receipt.status == 0, !paused, ProxyManager.shared.preferences.enabled {
                    job.proxyFailures = Array(Set((job.proxyFailures ?? []) + [job.proxyLastNode ?? ""]))
                    if network.connected && (job.proxyPort ?? -1) > 0 { ProxyManager.shared.recordOutcome(node: job.proxyLastNode, errorCode: receipt.error, scope: job.proxyScope ?? "legacy") }
                }
                job.failureStage = "upload_response"
                job.resources[index].responsePath = nil
                job.attempts += 1
                if !paused {
                    if !network.connected || (settings.wifiOnly && !network.wifi) { job.state = .waiting; job.error = "WAITING_NETWORK"; job.retryAt = nil }
                    else { job.retryFailure(receipt.error, policy: attemptPolicy) }
                }
            }
            try await persist(job, recoveryBudget: job.recovery); transfer.acknowledge(receipt); await pump()
        } catch { notice = error.localizedDescription }
    }
    func pause(_ id: String) async {
        guard var job = lookupJob(id), job.account == account, job.state != .completed, job.state != .cancelled else { return }
        exports[id]?.cancel("JOB_PAUSED")
        executionLeases[id]?.cancel("JOB_PAUSED")
        job.state = .paused; try? await persist(job)
        await coreAdapter.mirrorNativeState(job)
        await transfer.pause(jobID: id)
    }
    func pauseAll() async {
        await pauseJobs(Set(jobs.lazy.filter { $0.account == self.account && ($0.state.active || $0.state == .queued || $0.state == .waiting) }.map(\.id)))
    }
    func pauseJobs(_ selected: Set<String>) async {
        guard !editingQueue else { return }
        let values = jobs.filter { selected.contains($0.id) && $0.account == account && $0.unfinished && $0.state != .cancelled }
        let ids = Set(values.map(\.id))
        for (id, control) in exports where ids.contains(id) { control.cancel("JOB_PAUSED") }
        for (id, lease) in executionLeases where ids.contains(id) { lease.cancel("JOB_PAUSED") }
        var changes = values
        for index in changes.indices {
            changes[index].state = .paused; changes[index].updated = Date()
            changes[index].generation = (changes[index].generation ?? 0) + 1
        }
        do { try await persistBatch(changes, intent: .pause) } catch { fatalStorage(error) }
        for task in await transfer.tasks() where ids.contains(task.taskDescription?.components(separatedBy: ":").first ?? "") { task.suspend() }
        // Batch pause is mirrored into the core state machine in one
        // call (`batch_pause`, per-task results). Until the core knows
        // the action, each paused job is mirrored individually — the
        // old "re-sync on next processRouted entry" gap is gone: the
        // core is paused here, at pause time, not on re-entry.
        if await coreAdapter.batchPause(taskIDs: ids) == nil {
            for job in changes { await coreAdapter.mirrorNativeState(job) }
        }
    }
    func resumeJobs(_ selected: Set<String>) async {
        guard initialized, !switching, !updatingNetwork, !storageFailed, !editingQueue, !recoveryRequired else { return }
        editingQueue = true
        while !workers.isDisjoint(with: selected) { try? await Task.sleep(for: .milliseconds(50)) }
        let tasks = await transfer.tasks()
        let transports = Set(tasks.map(\.taskIdentifier))
        let useProxy = ProxyManager.shared.preferences.enabled
        var changes: [BackupJob] = [], resumed = Set<String>()
        for var value in jobs where selected.contains(value.id) && value.account == account && [.paused, .failed, .attention].contains(value.state) {
            value.requestStagingRecovery()
            uploadPlans.removeValue(forKey: value.id)
            let restartTransport = useProxy || (value.proxyPort ?? 0) > 0 || value.repairStaging == true
            for index in value.resources.indices {
                if restartTransport || !transports.contains(value.resources[index].transportID ?? -1) { value.resources[index].transportID = nil }
            }
            value.error = ""; value.retryAt = nil; value.attempts = 0; value.sourceWaits = 0; value.confirmationRetries = 0
            value.resetRecoveryAllowance(); value.transferWatch = nil; transferWatches[value.id] = nil; cloudClocks[value.id] = nil; cloudSeconds[value.id] = nil; transferClocks[value.id] = nil
            value.state = value.resources.contains { $0.transportID != nil } ? .transferring : .queued
            changes.append(value); resumed.insert(value.id)
            if changes.count % QueueScaling.chunkSize == 0 { await Task.yield() }
        }
        do { try await persistBatch(changes) } catch { editingQueue = false; fatalStorage(error); return }
        for task in tasks {
            guard let id = task.taskDescription?.components(separatedBy: ":").first, resumed.contains(id), let value = lookupJob(id) else { continue }
            if !value.resources.contains(where: { $0.transportID == task.taskIdentifier }) { task.cancel() }
            else if value.state == .transferring && network.connected && (!value.settings.wifiOnly || network.wifi) { task.resume() }
        }
        // Batch resume is mirrored into the core state machine in one
        // call (`batch_resume`, per-task results); until the core knows
        // the action, each resumed job returns to `queued` individually.
        // Either way the core is resumed here, at resume time.
        if await coreAdapter.batchResume(taskIDs: resumed) == nil {
            for job in changes { await coreAdapter.resumeCoreJob(job) }
        }
        editingQueue = false
        await applyNetworkSettings(); await pump()
    }
    func resume(_ id: String, useCurrentConfirmationPolicy: Bool = false) async {
        guard !recoveryRequired, !editingQueue else { return }
        guard !updatingNetwork else { notice = L10n.text("正在应用网络设置，请稍后继续任务。"); return }
        if workers.contains(id) {
            if lookupJob(id)?.state != .paused { notice = L10n.text("此任务正在处理，请等待本次检查结束。"); return }
            while workers.contains(id) { try? await Task.sleep(for: .milliseconds(50)) }
        }
        guard !updatingNetwork, !switching else { return }
        guard var job = lookupJob(id), job.account == account, job.state != .completed, job.state != .cancelled else { return }
        job.requestStagingRecovery()
        if useCurrentConfirmationPolicy { job.settings.strictLiveConfirmation = settings.requiresStrictConfirmation }
        uploadPlans.removeValue(forKey: id)
        if ProxyManager.shared.preferences.enabled || (job.proxyPort ?? 0) > 0 || job.repairStaging == true {
            await transfer.cancel(jobID: id)
            for index in job.resources.indices { job.resources[index].transportID = nil }
        }
        job.error = ""; job.retryAt = nil; job.attempts = 0; job.sourceWaits = 0; job.confirmationRetries = 0
        job.resetRecoveryAllowance(); job.transferWatch = nil; transferWatches[id] = nil; cloudClocks[id] = nil; cloudSeconds[id] = nil; transferClocks[id] = nil
        let liveTasks = await transfer.tasks()
        for index in job.resources.indices {
            if let transportID = job.resources[index].transportID, !liveTasks.contains(where: { $0.taskIdentifier == transportID }) { job.resources[index].transportID = nil }
        }
        if job.resources.contains(where: { $0.transportID != nil }) {
            job.state = .transferring; try? await persist(job, recoveryBudget: job.recovery); await transfer.resume(jobID: id)
        } else {
            job.state = .queued; try? await persist(job, recoveryBudget: job.recovery)
        }
        // Unified core: a resumed core task returns to queued; the next
        // pipeline run walks it forward.
        await coreAdapter.resumeCoreJob(job)
        await pump()
    }
    func allowReuploadAfterMissingHistory(_ id: String) async {
        guard !workers.contains(id), !switching, !storageFailed,
              var job = lookupJob(id), job.account == account,
              job.state == .attention, job.error == "PREVIOUS_BACKUP_NOT_VISIBLE" else { return }
        job.allowMissingPriorUpload = true
        do { try await persist(job); await resume(id) } catch { return }
    }
    func applyConfirmationPolicyToPending() async {
        let ids = visibleJobs.filter { [.paired, .confirming].contains($0.state) && $0.confirmationOnly }.map(\.id)
        for id in ids {
            await pause(id)
            await resume(id, useCurrentConfirmationPolicy: true)
        }
    }
    func cancel(_ id: String) async {
        guard var job = lookupJob(id), job.account == account, job.state != .completed else { return }
        exports[id]?.cancel("JOB_PAUSED")
        uploadPlans.removeValue(forKey: id)
        executionLeases[id]?.cancel("JOB_PAUSED")
        job.state = .cancelled; try? await persist(job)
        await coreAdapter.mirrorNativeState(job)
        await transfer.cancel(jobID: id)
    }
    func removeUnfinished(_ ids: Set<String>) async {
        guard !editingQueue, !switching else { return }
        let changes = jobs.filter { ids.contains($0.id) && $0.account == account && $0.unfinished }
        let removing = Set(changes.map(\.id))
        for (id, control) in exports where removing.contains(id) { control.cancel("JOB_PAUSED") }
        do { try await persistBatch(changes, intent: .remove) } catch { fatalStorage(error); return }
        for task in await transfer.tasks() where removing.contains(task.taskDescription?.components(separatedBy: ":").first ?? "") { task.cancel() }
        // Batch cancel: the removed jobs are cancelled in the core too,
        // so a later resume or restore never revives them. (The stored
        // copies are reconciled to cancelled+hidden inside
        // persistBatch; mirror the same end state here.)
        for var job in changes { job.removeFromActivity(); await coreAdapter.mirrorNativeState(job) }
        completedAssets.reset(account: account); assetStates = [:]; updateAssetStates(jobs)
        await collectFinishedStaging()
    }
    /// Legacy-migration preview (stage-2, code-ready only). Reads old
    /// jobs / settings / Keychain accounts, maps them through the core's
    /// `migrate_legacy`, and reports what would migrate — it writes
    /// nothing, deletes nothing and converts nothing. Not called from
    /// `boot()`: the actual migration runs only when Yuto enables it,
    /// after this preview has been reviewed. See `LegacyMigration`.
    func migrationPreview() async -> LegacyMigrationReport? {
        guard let store else { return nil }
        return await LegacyMigration.preview(store: store, jobs: jobs, adapter: coreAdapter)
    }
    var diagnostics: String {
        let data: [String: Any] = ["version": 2, "job_count": jobs.count,
            "states": Dictionary(grouping: jobs, by: { $0.state.rawValue }).mapValues(\.count),
            "error_codes": jobs.map(\.error).filter { !$0.isEmpty }, "runtime": engine.runtime,
            "failure_stages": Dictionary(grouping: jobs.filter { !$0.error.isEmpty }, by: { $0.failureStage ?? "legacy_unknown" }).mapValues(\.count),
            "file_error_codes": jobs.compactMap(\.failureSystemCode),
            "apple_pair": applePairAvailable, "live_cleanup": false, "local_cleanup": false, "cleanup_provider": "google_photos", "staged_bytes": stagedBytes,
            "pair_routes": Dictionary(grouping: jobs.flatMap { $0.livePairs ?? [] }, by: { $0.route ?? "unselected" }).mapValues(\.count),
            "pair_pending_submissions": jobs.flatMap { $0.livePairs ?? [] }.filter { $0.submitted && !$0.confirmed }.count,
            "confirmation_checks": jobs.reduce(0) { $0 + ($1.confirmationChecks ?? 0) },
            "confirmation_last_seconds_max": jobs.compactMap(\.lastConfirmationSeconds).max() ?? 0,
            "storage_failed": storageFailed, "credential_storage_available": credentialStorageAvailable,
            "initialized": initialized, "engine_ready": engine.ready, "engine_busy": engine.busy,
            "account_switching": switching, "queue_recovery_required": recoveryRequired, "queue_adding": enqueueing,
            "pipeline_mode": (settings.pipelineMode ?? .automatic).rawValue, "pipeline_limits": pipelineLimits.diagnostic,
            "pipeline_device": pipelineDevice.machine, "pipeline_stages": pipelineActivity().reduce(into: [String: Int]()) { $0[$1.key.rawValue] = $1.value },
            "app_version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            "app_build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
            "os": ProcessInfo.processInfo.operatingSystemVersionString]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys])) ?? Data(), as: UTF8.self)
    }
}
