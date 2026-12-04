import SwiftUI
import Photos
import PhotosUI
import AVKit

private struct AssetSelection: Identifiable { var asset: PHAsset; var id: String { asset.localIdentifier } }

private enum LibraryAvailabilityFilter: String, CaseIterable, Identifiable {
    case all, local, cloud
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return L10n.text("全部")
        case .local: return L10n.text("本地")
        case .cloud: return "iCloud"
        }
    }
}

struct LibraryView: View {
    @ObservedObject private var language = LanguagePreferences.shared
    @EnvironmentObject private var model: HarborModel
    @ObservedObject private var localScanner = LocalAvailabilityScanner.shared
    @State private var selecting = false
    @State private var selected = Set<String>()
    @State private var filter = "all"
    @State private var backupFilter: LibraryBackupFilter = .all
    @State private var availabilityFilter: LibraryAvailabilityFilter = .all
    @State private var album = ""
    @State private var detail: AssetSelection?
    @State private var confirm = false
    @State private var openCloudFetch = false
    private func matchesAvailability(_ asset: PHAsset, _ mode: LibraryAvailabilityFilter) -> Bool {
        switch mode {
        case .all: return true
        case .local: return localScanner.isLocalCached(asset) == true
        case .cloud: return localScanner.isLocalCached(asset) != true
        }
    }
    var assets: [PHAsset] {
        model.library.filteredAssets(album: album, media: filter, backup: backupFilter, account: model.account, completed: model.completedAssets)
            .filter { matchesAvailability($0, availabilityFilter) }
    }
    var body: some View {
        VStack(spacing: 0) {
            if model.library.status == .authorized || model.library.status == .limited {
                if model.library.status == .limited {
                    HStack { Label(L10n.text("仅显示已授权内容"), systemImage: "lock"); Spacer(); Button(L10n.text("管理")) { model.library.manageLimited() } }.font(.caption).padding().background(Color(uiColor: .secondarySystemGroupedBackground))
                }
                HStack {
                    Menu {
                        Button(L10n.text("全部可访问项目")) { album = "" }
                        ForEach(model.library.albums) { group in Button("\(group.title) · \(group.count)") { album = group.id } }
                    } label: { Label(model.library.albums.first(where: { $0.id == album })?.title ?? L10n.text("最近项目"), systemImage: "chevron.down").font(.subheadline.bold()) }
                    Spacer()
                    Text(L10n.text("{0} 项", [String(describing: assets.count.formatted())])).font(.caption).foregroundStyle(.secondary)
                }.padding(.horizontal).padding(.vertical, 10)
                Picker(L10n.text("备份状态"), selection: $backupFilter) {
                    ForEach(LibraryBackupFilter.allCases) { value in
                        Text(value.title).tag(value)
                    }
                }.pickerStyle(.segmented).padding(.horizontal).accessibilityIdentifier("library.backupFilter")
                Picker(L10n.text("存储位置"), selection: $availabilityFilter) {
                    ForEach(LibraryAvailabilityFilter.allCases) { value in
                        Text(value.title).tag(value)
                    }
                }.pickerStyle(.segmented).padding(.horizontal).padding(.top, 6).accessibilityIdentifier("library.availabilityFilter")
                HStack {
                    Text(L10n.text("备份状态以当前账号的记录为准。")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if localScanner.isIncomplete {
                        Text(L10n.text("统计中…")).font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal).padding(.vertical, 6)
                if assets.isEmpty { ContentUnavailableView(L10n.text("没有可显示的项目"), systemImage: "photo", description: Text(L10n.text("调整筛选条件或相册访问权限。"))) }
                else {
                    PhotoGrid(assets: assets, revisionKey: "\(album):\(filter):\(backupFilter.rawValue):\(availabilityFilter.rawValue):\(model.account):\(backupFilter == .all ? 0 : model.completedAssets.revision)", manager: model.library.images, selecting: selecting, selected: selected, states: model.assetStates, account: model.account) { asset in
                        if selecting {
                            if selected.contains(asset.localIdentifier) { selected.remove(asset.localIdentifier) } else { selected.insert(asset.localIdentifier) }
                        } else { detail = AssetSelection(asset: asset) }
                    }
                }
                if selecting {
                    HStack(spacing: 10) {
                        Text(L10n.text("已选择 {0} 项", [String(describing: selected.count)])).font(.subheadline)
                        Spacer()
                        Button(L10n.text("拉取原图到本地"), systemImage: "icloud.and.arrow.down") {
                            let picked = model.library.assets.filter { selected.contains($0.localIdentifier) }
                            let completedIDs = Set(model.library.assets.filter {
                                model.completedAssets.containsAssetID($0.localIdentifier, account: model.account)
                            }.map(\.localIdentifier))
                            CloudOriginalFetcher.shared.enqueueSelected(assets: picked, completedAssetIDs: completedIDs)
                            selecting = false
                            selected = []
                            openCloudFetch = true
                        }.buttonStyle(.bordered).disabled(selected.isEmpty)
                        Button(L10n.text("备份"), systemImage: "icloud.and.arrow.up") { confirm = true }.buttonStyle(.borderedProminent).disabled(selected.isEmpty || model.account.isEmpty)
                    }.padding().background(.bar)
                }
            } else {
                ContentUnavailableView {
                    Label(L10n.text("你的照片，尽在这里"), systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text(L10n.text("允许访问后，直接浏览并备份照片、视频与 Live Photo。也可以仅授权部分内容。"))
                } actions: {
                    Button(L10n.text("允许访问相册")) { Task { await model.library.authorize() } }.buttonStyle(.borderedProminent)
                    if model.library.status == .denied || model.library.status == .restricted {
                        Button(L10n.text("打开系统设置")) { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                    }
                }
            }
        }
        .navigationTitle(L10n.text("照片"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            localScanner.scheduleScan(assets: model.library.assets, revision: model.library.revision)
        }
        .onChange(of: model.library.revision) { _, rev in
            localScanner.scheduleScan(assets: model.library.assets, revision: rev)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu { Picker(L10n.text("媒体类型"), selection: $filter) { Text(L10n.text("全部")).tag("all"); Text(L10n.text("照片")).tag("photo"); Text(L10n.text("视频")).tag("video"); Text("Live Photo").tag("live") } } label: { Image(systemName: "line.3.horizontal.decrease.circle") }.accessibilityLabel(L10n.text("筛选照片"))
            }
            ToolbarItem(placement: .topBarTrailing) { Button(selecting ? L10n.text("完成") : L10n.text("选择")) { selecting.toggle(); if !selecting { selected = [] } } }
            if selecting { ToolbarItem(placement: .bottomBar) { Button(L10n.text("选择当前范围全部")) { selected.formUnion(assets.map(\.localIdentifier)) } } }
        }
        .navigationDestination(isPresented: $openCloudFetch) { CloudFetchView() }
        .sheet(item: $detail) { item in NavigationStack { AssetDetailView(asset: item.asset) }.environmentObject(model) }
        .confirmationDialog(L10n.text("备份已选项目"), isPresented: $confirm, titleVisibility: .visible) {
            Button(L10n.text("开始备份 {0} 项", [String(describing: selected.count)])) { Task {
                await model.enqueue(model.library.assets.filter { selected.contains($0.localIdentifier) }); selecting = false; selected = []
            } }
        } message: { Text("\(model.settings.quality.title) · \(model.settings.live.title)\n\(model.settings.edits.title)") }
    }
}

private struct PhotoGrid: UIViewRepresentable {
    let languageCode = L10n.language.rawValue
    var assets: [PHAsset]
    var revisionKey: String
    let manager: PHCachingImageManager
    var selecting: Bool
    var selected: Set<String>
    var states: [String: AssetBackupState]
    var account: String
    var tapped: (PHAsset) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout(); layout.minimumInteritemSpacing = 2; layout.minimumLineSpacing = 2
        let grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
        grid.backgroundColor = .systemBackground
        grid.register(PhotoCell.self, forCellWithReuseIdentifier: "photo")
        grid.delegate = context.coordinator
        context.coordinator.attach(to: grid)
        return grid
    }
    func updateUIView(_ grid: UICollectionView, context: Context) {
        let previous = context.coordinator.parent
        context.coordinator.parent = self
        context.coordinator.applySnapshot(assets: assets, languageChanged: previous.languageCode != languageCode)
        for path in grid.indexPathsForVisibleItems {
            guard let id = context.coordinator.dataSource?.itemIdentifier(for: path),
                  let asset = context.coordinator.assetsByID[id],
                  let cell = grid.cellForItem(at: path) as? PhotoCell else { continue }
            cell.badge.text = selecting ? (selected.contains(id) ? "✓" : "○") : ""
            cell.applyState(state(for: asset), selecting: selecting, skipped: states[id]?.skipped == true)
            cell.accessibilityTraits = selected.contains(id) ? [.button, .selected] : .button
        }
    }
    func state(for asset: PHAsset) -> JobState? {
        guard let value = states[asset.localIdentifier], value.account == account, value.revision == PhotoLibrary.stamp(asset) else { return nil }
        return value.state
    }
    final class Coordinator: NSObject, UICollectionViewDelegateFlowLayout {
        var parent: PhotoGrid
        var dataSource: UICollectionViewDiffableDataSource<Int, String>?
        var assetsByID: [String: PHAsset] = [:]
        var appliedIDs: [String] = []
        init(_ parent: PhotoGrid) { self.parent = parent }

        func attach(to grid: UICollectionView) {
            dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: grid) { [weak self] collectionView, indexPath, id in
                let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "photo", for: indexPath) as! PhotoCell
                guard let self, let asset = self.assetsByID[id] else { return cell }
                cell.configure(asset, manager: self.parent.manager)
                cell.badge.text = self.parent.selecting ? (self.parent.selected.contains(id) ? "✓" : "○") : ""
                cell.applyState(self.parent.state(for: asset), selecting: self.parent.selecting, skipped: self.parent.states[id]?.skipped == true)
                cell.accessibilityTraits = self.parent.selected.contains(id) ? [.button, .selected] : .button
                return cell
            }
            applySnapshot(assets: parent.assets, languageChanged: false)
        }

        func applySnapshot(assets: [PHAsset], languageChanged: Bool) {
            var map: [String: PHAsset] = [:]
            map.reserveCapacity(assets.count)
            var ids: [String] = []
            ids.reserveCapacity(assets.count)
            for asset in assets {
                let id = asset.localIdentifier
                if map[id] == nil {
                    map[id] = asset
                    ids.append(id)
                }
            }
            assetsByID = map
            guard ids != appliedIDs || languageChanged else { return }
            appliedIDs = ids
            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0])
            snapshot.appendItems(ids, toSection: 0)
            dataSource?.apply(snapshot, animatingDifferences: false)
        }

        func collectionView(_ grid: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
            let width = max(1, floor((grid.bounds.width - 4) / 3)); return CGSize(width: width, height: width)
        }

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            guard let id = dataSource?.itemIdentifier(for: indexPath), let asset = assetsByID[id] else { return }
            parent.tapped(asset)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            Task { @MainActor in LocalAvailabilityScanner.shared.setGridScrolling(true) }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                notifyScrollStopped(scrollView)
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            notifyScrollStopped(scrollView)
        }

        private func notifyScrollStopped(_ scrollView: UIScrollView) {
            var visibleIDs = Set<String>()
            if let grid = scrollView as? UICollectionView {
                for path in grid.indexPathsForVisibleItems {
                    if let id = dataSource?.itemIdentifier(for: path) {
                        visibleIDs.insert(id)
                    }
                }
            }
            Task { @MainActor in
                LocalAvailabilityScanner.shared.updateVisiblePriorityIDs(visibleIDs)
                LocalAvailabilityScanner.shared.setGridScrolling(false)
            }
        }
    }
}

private final class PhotoCell: UICollectionViewCell {
    private static let thumbnailCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 800
        return c
    }()
    let image = UIImageView(), badge = UILabel(), subtitle = UILabel()
    let cloud = UIImageView()
    var request: PHImageRequestID?
    var representedID = ""
    weak var manager: PHCachingImageManager?
    override init(frame: CGRect) {
        super.init(frame: frame)
        image.contentMode = .scaleAspectFill; image.clipsToBounds = true; image.backgroundColor = .secondarySystemBackground
        badge.textColor = .white; badge.font = .systemFont(ofSize: 25, weight: .bold); badge.textAlignment = .right
        subtitle.textColor = .white; subtitle.font = .preferredFont(forTextStyle: .caption2); subtitle.adjustsFontForContentSizeCategory = true
        cloud.tintColor = .white; cloud.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.8); cloud.layer.cornerRadius = 5; cloud.contentMode = .scaleAspectFit
        for view in [image, badge, subtitle, cloud] { view.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview(view) }
        NSLayoutConstraint.activate([
            image.topAnchor.constraint(equalTo: contentView.topAnchor), image.leadingAnchor.constraint(equalTo: contentView.leadingAnchor), image.trailingAnchor.constraint(equalTo: contentView.trailingAnchor), image.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            badge.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -6), badge.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            subtitle.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6), subtitle.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            cloud.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6), cloud.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6), cloud.widthAnchor.constraint(equalToConstant: 25), cloud.heightAnchor.constraint(equalToConstant: 22)
        ])
        isAccessibilityElement = true; accessibilityTraits = .button
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    func applyState(_ state: JobState?, selecting: Bool, skipped: Bool = false) {
        cloud.isHidden = selecting || state == nil || state == .cancelled
        accessibilityValue = state == .completed && skipped ? L10n.text("已存在，跳过") : state?.title
        guard let state else { return }
        let symbol = state == .paired ? "checkmark.circle.fill" : state == .completed ? "checkmark.icloud.fill" : state == .failed || state == .attention ? "exclamationmark.icloud" : state == .paused ? "pause.circle.fill" : "icloud.and.arrow.up"
        cloud.tintColor = state == .paired ? .systemBlue : state == .completed ? (skipped ? .systemGray : .systemGreen) : .white
        cloud.backgroundColor = (state == .paired || state == .completed ? UIColor.black : UIColor.systemBlue).withAlphaComponent(0.8)
        cloud.image = UIImage(systemName: symbol)
    }
    override func prepareForReuse() {
        super.prepareForReuse()
        if let request { manager?.cancelImageRequest(request) }
        request = nil; representedID = ""; image.image = nil
    }
    func configure(_ asset: PHAsset, manager: PHCachingImageManager) {
        let id = asset.localIdentifier
        subtitle.text = asset.mediaType == .video ? String(format: "%d:%02d", Int(asset.duration) / 60, Int(asset.duration) % 60) : asset.mediaSubtypes.contains(.photoLive) ? "◉ LIVE" : ""
        accessibilityLabel = "\(asset.mediaType == .video ? "视频" : asset.mediaSubtypes.contains(.photoLive) ? "Live Photo" : "照片")，\(asset.creationDate.map { L10n.date($0, time: .short) } ?? "")"
        if representedID == id && image.image != nil { return }
        if let request { self.manager?.cancelImageRequest(request) }
        self.manager = manager; representedID = id
        if let cached = Self.thumbnailCache.object(forKey: id as NSString) {
            image.image = cached
            return
        }
        let options = PHImageRequestOptions(); options.deliveryMode = .opportunistic; options.resizeMode = .fast; options.isNetworkAccessAllowed = false
        request = manager.requestImage(for: asset, targetSize: CGSize(width: 360, height: 360), contentMode: .aspectFill, options: options) { [weak self] delivered, _ in
            guard let delivered else { return }
            Self.thumbnailCache.setObject(delivered, forKey: id as NSString)
            DispatchQueue.main.async {
                if self?.representedID == id { self?.image.image = delivered }
            }
        }
    }
}

struct AssetDetailView: View {
    @ObservedObject private var language = LanguagePreferences.shared
    @EnvironmentObject private var model: HarborModel
    @ObservedObject private var localScanner = LocalAvailabilityScanner.shared
    @Environment(\.dismiss) private var dismiss
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var live: PHLivePhoto?
    @State private var player: AVPlayer?
    @State private var loading = true
    @State private var previewError = false
    @State private var previewRequest: PHImageRequestID?
    @State private var information = false
    @State private var filename = false
    @State private var sizes: [Int: Int64] = [:]
    @State private var sizeFailed = false
    @State private var downloadSize = false
    @State private var sizeReadID = UUID()
    @State private var sharing = false
    @State private var shareReady = false
    @State private var shareError = false
    @AppStorage("picharbor.liveShareNotice.accepted.v1") private var liveShareNoticeAccepted = false
    @State private var shareNotice = false
    @State private var shareFiles: [URL] = []
    @State private var shareDirectory: URL?
    @State private var shareTask: Task<Void, Never>?
    @State private var shareControl: ExportControl?
    var resources: [PHAssetResource] { AssetInformation.resources(asset) }
    var name: String { resources.first?.originalFilename ?? L10n.text("照片或视频") }
    var typeName: String { asset.mediaSubtypes.contains(.photoLive) ? "Live Photo" : asset.mediaType == .video ? L10n.text("视频") : L10n.text("照片") }
    var sizeText: String {
        if !resources.isEmpty && sizes.count == resources.count { return ByteCountFormatter.string(fromByteCount: sizes.values.reduce(0, +), countStyle: .file) }
        return sizeFailed ? L10n.text("原件暂不可用，可能需要从 iCloud 下载。") : L10n.text("正在读取大小…")
    }
    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if let player { VideoPlayer(player: player) }
                else if let live { LivePreview(photo: live) }
                else if let image { Image(uiImage: image).resizable().scaledToFit() }
                if loading { ProgressView().tint(.white) }
                if previewError { Text(L10n.text("预览暂不可用，原件可能需要从 iCloud 下载。")).foregroundStyle(.white).padding() }
            }
            VStack(alignment: .leading, spacing: 12) {
                Button { filename = true } label: { Text(name).font(.headline).lineLimit(1).truncationMode(.middle) }.buttonStyle(.plain)
                    .contextMenu { Button(L10n.text("复制文件名"), systemImage: "doc.on.doc") { UIPasteboard.general.string = name } }
                Text(asset.creationDate.map { L10n.date($0, date: .long, time: .short) } ?? L10n.text("照片详情")).font(.headline)
                Text(sizeText + " · " + typeName).font(.subheadline).foregroundStyle(.secondary)
                if sizeFailed { Button(L10n.text("下载原件并读取大小")) { downloadSize = true; sizeReadID = UUID() } }
                if sharing { HStack { ProgressView(); Text(L10n.text("正在准备分享，可能需要下载原件…")); Button(L10n.text("取消")) { shareControl?.cancel("JOB_PAUSED"); shareTask?.cancel() } }.font(.caption) }
                Button { Task { await model.enqueue([asset]) } } label: { Label(L10n.text("备份此项目"), systemImage: "icloud.and.arrow.up").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).disabled(model.account.isEmpty)
                if let job = model.visibleJobs.first(where: { $0.assetID == asset.localIdentifier }) { NavigationLink { JobDetailView(id: job.id) } label: { Label(job.displayStatus, systemImage: "clock") } }
            }.padding()
        }
        .navigationTitle(L10n.text("照片详情")).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(L10n.text("关闭")) { dismiss() } }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { information = true } label: { Image(systemName: "info.circle") }.accessibilityLabel(L10n.text("详情")).accessibilityIdentifier("photo.info")
                Button {
                    if asset.mediaSubtypes.contains(.photoLive) && !liveShareNoticeAccepted { shareNotice = true }
                    else { prepareShare() }
                } label: { Image(systemName: "square.and.arrow.up") }.accessibilityLabel(L10n.text("分享")).disabled(sharing).accessibilityIdentifier("photo.share")
            }
        }
        .sheet(isPresented: $information) { NavigationStack { AssetInformationView(asset: asset, resources: resources, sizes: sizes) }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
        .sheet(isPresented: $filename) { NavigationStack { ScrollView { Text(name).textSelection(.enabled).padding() }.navigationTitle(L10n.text("完整文件名")).toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("完成")) { filename = false } } } }.presentationDetents([.medium]) }
        .sheet(isPresented: $shareReady, onDismiss: cleanShare) { AssetShareSheet(files: shareFiles) }
        .alert(L10n.text("分享 Live Photo"), isPresented: $shareNotice) {
            Button(L10n.text("继续分享")) { liveShareNoticeAccepted = true; prepareShare() }
            Button(L10n.text("取消"), role: .cancel) {}
        } message: { Text(L10n.text("此处会将照片和配对视频作为两个文件分享。如需分享为一张动态照片，请前往 iPhone 自带的“照片”应用。")) }
        .alert(L10n.text("暂时无法分享"), isPresented: $shareError) { Button(L10n.text("好"), role: .cancel) {} } message: { Text(L10n.text("请检查照片权限、网络和可用空间后重试。")) }
        .task(id: sizeReadID) {
            sizes = [:]; sizeFailed = false
            do {
                guard !resources.isEmpty else { throw HarborError("RESOURCE_MISSING") }
                for (index, resource) in resources.enumerated() {
                    let size = try await AssetByteRequest().size(resource, network: downloadSize)
                    try Task.checkCancellation(); sizes[index] = size
                }
            } catch { if !Task.isCancelled { sizeFailed = true } }
        }
        .onAppear { load() }.onDisappear {
            player?.pause()
            if let request = previewRequest { model.library.images.cancelImageRequest(request) }
            if !shareReady { shareControl?.cancel("JOB_PAUSED"); shareTask?.cancel() }
        }
    }
    private func cleanShare() {
        if let shareDirectory { try? FileManager.default.removeItem(at: shareDirectory) }
        shareDirectory = nil; shareFiles = []
    }
    private func prepareShare() {
        guard !sharing else { return }
        sharing = true
        let control = ExportControl(wifiOnly: false); shareControl = control
        shareTask = Task { @MainActor in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Share-" + UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                guard !resources.isEmpty else { throw HarborError("RESOURCE_MISSING") }
                var files: [URL] = []
                for (index, resource) in resources.enumerated() {
                    try Task.checkCancellation()
                    let folder = directory.appendingPathComponent(String(index)); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let url = folder.appendingPathComponent((resource.originalFilename as NSString).lastPathComponent)
                    try await PhotoResourceWriter.write(resource: resource, url: url, control: control); files.append(url)
                }
                try Task.checkCancellation()
                shareDirectory = directory; shareFiles = files; shareReady = true
            } catch {
                try? FileManager.default.removeItem(at: directory)
                if !Task.isCancelled { shareError = true }
            }
            sharing = false; shareControl = nil
        }
    }
    private func load() {
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions(); options.isNetworkAccessAllowed = true
            previewRequest = model.library.images.requestPlayerItem(forVideo: asset, options: options) { value, _ in
                Task { @MainActor in loading = false; previewError = value == nil; if let value { player = AVPlayer(playerItem: value) } }
            }
        } else if asset.mediaSubtypes.contains(.photoLive) {
            let options = PHLivePhotoRequestOptions(); options.isNetworkAccessAllowed = true
            previewRequest = model.library.images.requestLivePhoto(for: asset, targetSize: CGSize(width: 1200, height: 1600), contentMode: .aspectFit, options: options) { value, info in
                Task { @MainActor in live = value; loading = info?[PHImageResultIsDegradedKey] as? Bool == true; previewError = value == nil && !loading }
            }
        } else {
            let options = PHImageRequestOptions(); options.isNetworkAccessAllowed = true
            previewRequest = model.library.images.requestImage(for: asset, targetSize: CGSize(width: 1600, height: 2000), contentMode: .aspectFit, options: options) { value, info in
                Task { @MainActor in image = value; loading = info?[PHImageResultIsDegradedKey] as? Bool == true; previewError = value == nil && !loading }
            }
        }
    }
}

private struct LivePreview: UIViewRepresentable {
    let photo: PHLivePhoto
    func makeUIView(context: Context) -> PHLivePhotoView { let view = PHLivePhotoView(); view.contentMode = .scaleAspectFit; return view }
    func updateUIView(_ view: PHLivePhotoView, context: Context) { view.livePhoto = photo }
}
