import SwiftUI
import Photos

struct CloudFetchView: View {
    @ObservedObject private var language = LanguagePreferences.shared
    @EnvironmentObject private var model: HarborModel
    @ObservedObject private var scanner = LocalAvailabilityScanner.shared
    @ObservedObject private var fetcher = CloudOriginalFetcher.shared
    @State private var showPicker = false
    @State private var showFailureDetails = false

    var body: some View {
        Form {
            Section(L10n.text("本地原图状态")) {
                LabeledContent(L10n.text("图库总数"), value: scanner.totalCount.formatted())
                LabeledContent(L10n.text("本地原图"), value: scanner.localOriginalCount.formatted())
                LabeledContent(L10n.text("iCloud 未下载"), value: scanner.cloudOnlyCount.formatted())
                if scanner.scanning {
                    ProgressView(value: Double(scanner.scannedCount), total: Double(max(1, scanner.totalCount))) {
                        Text(L10n.text("后台检测本地状态… {0}/{1}", [String(scanner.scannedCount), String(scanner.totalCount)]))
                            .font(.caption)
                    }
                }
                LabeledContent(L10n.text("设备可用空间"), value: ByteCountFormatter.string(fromByteCount: fetcher.availableSpaceBytes, countStyle: .file))
            }

            Section(L10n.text("拉取范围与条件")) {
                Picker(L10n.text("拉取范围"), selection: $fetcher.scope) {
                    ForEach(CloudFetchScope.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }.disabled(fetcher.running)

                if fetcher.scope == .album {
                    Picker(L10n.text("选择相册"), selection: $fetcher.selectedAlbumID) {
                        Text(L10n.text("请选择")).tag("")
                        ForEach(model.library.albums) { group in
                            Text("\(group.title) · \(group.count)").tag(group.id)
                        }
                    }.disabled(fetcher.running)
                }

                if fetcher.scope == .dateRange {
                    DatePicker(L10n.text("开始日期"), selection: $fetcher.fromDate, displayedComponents: .date).disabled(fetcher.running)
                    DatePicker(L10n.text("结束日期"), selection: $fetcher.toDate, displayedComponents: .date).disabled(fetcher.running)
                }

                if fetcher.scope == .selectedMedia {
                    Button {
                        showPicker = true
                    } label: {
                        HStack {
                            Label(L10n.text("选择要拉取的媒体"), systemImage: "photo.on.rectangle.angled")
                            Spacer()
                            Text(L10n.text("已选 {0} 项", [String(fetcher.selectedAssetIDs.count)]))
                                .foregroundStyle(.secondary)
                        }
                    }.disabled(fetcher.running)
                }

                Toggle(L10n.text("优先拉取未备份项"), isOn: $fetcher.prioritizeUnbackedUp).disabled(fetcher.running)
                Toggle(L10n.text("仅在 Wi-Fi 下拉取"), isOn: $fetcher.wifiOnly)
                Toggle(L10n.text("仅在充电时拉取"), isOn: $fetcher.chargingOnly)
            }

            Section {
                if fetcher.totalCount > 0 {
                    ProgressView(value: fetcher.fraction) {
                        Text(L10n.text("已完成 {0}/{1} · 失败 {2}", [String(fetcher.doneCount), String(fetcher.totalCount), String(fetcher.failedCount)]))
                            .font(.subheadline)
                    }
                }
                if fetcher.failedCount > 0 {
                    Button {
                        showFailureDetails = true
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                Text(L10n.text("查看失败原因（{0}）", [String(fetcher.failedCount)]))
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                            if !fetcher.failureSummaryLine.isEmpty {
                                Text(fetcher.failureSummaryLine)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                if !fetcher.statusMessage.isEmpty {
                    Text(fetcher.statusMessage).font(.footnote).foregroundStyle(.secondary)
                }
                if fetcher.running {
                    Button(L10n.text("暂停拉取"), role: .cancel) { fetcher.pause() }
                } else {
                    if fetcher.remainingCount > 0 {
                        Button { fetcher.start() } label: {
                            Label(L10n.text("继续拉取（剩余 {0} 项）", [String(fetcher.remainingCount)]), systemImage: "play.circle.fill").font(.headline)
                        }
                    } else {
                        Button { prepareAndStart() } label: {
                            Label(L10n.text("开始拉取 iCloud 原图到本地"), systemImage: "icloud.and.arrow.down.fill").font(.headline)
                        }.disabled(fetcher.scope == .selectedMedia
                                   ? (fetcher.selectedAssetIDs.isEmpty && fetcher.totalCount == 0)
                                   : (scanner.cloudOnlyCount == 0 && fetcher.totalCount == 0))
                    }
                    if fetcher.failedCount > 0 {
                        Button(L10n.text("重试失败项（{0}）", [String(fetcher.failedCount)])) { fetcher.retryFailed() }
                    }
                    if fetcher.totalCount > 0 {
                        Button(L10n.text("清空队列"), role: .destructive) { fetcher.clearQueue() }
                    }
                }
            } header: {
                Text(L10n.text("拉取进度"))
            } footer: {
                Text(L10n.text("此功能与传输/备份解耦，仅把 iCloud 原图拉取到系统照片库，不删除任何本地照片。受 iOS 后台限制建议前台运行；若开启了系统「优化储存空间」，拉下来的原图仍可能被系统回收，建议拉完尽快备份或开启「下载并保留原件」。"))
            }
        }
        .navigationTitle(L10n.text("拉取 iCloud 原图到本地"))
        .onAppear {
            fetcher.refreshDeviceConditions()
            scanner.scheduleScan(assets: model.library.assets, revision: model.library.revision)
        }
        .sheet(isPresented: $showPicker) {
            NavigationStack {
                CloudFetchMediaPickerView()
            }
            .environmentObject(model)
        }
        .sheet(isPresented: $showFailureDetails) {
            NavigationStack {
                CloudFetchFailureSummaryView()
            }
        }
    }

    private func prepareAndStart() {
        let completedIDs = Set(model.library.assets
            .filter { model.completedAssets.containsAssetID($0.localIdentifier, account: model.account) }
            .map(\.localIdentifier))
        var albumIDs: Set<String>? = nil
        if fetcher.scope == .album && !fetcher.selectedAlbumID.isEmpty {
            let filtered = model.library.filteredAssets(album: fetcher.selectedAlbumID, media: "all", backup: .all, account: model.account, completed: model.completedAssets)
            albumIDs = Set(filtered.map(\.localIdentifier))
        }
        fetcher.buildQueue(from: model.library.assets, albumAssetIDs: albumIDs, completedAssetIDs: completedIDs)
        if fetcher.remainingCount > 0 {
            fetcher.start()
        }
    }
}

private struct CloudFetchFailureSummaryView: View {
    @ObservedObject private var fetcher = CloudOriginalFetcher.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if fetcher.failureSummaryGroups.isEmpty {
                Text(L10n.text("暂无失败记录。")).foregroundStyle(.secondary)
            } else {
                Section(L10n.text("失败原因汇总")) {
                    ForEach(fetcher.failureSummaryGroups) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(group.title).font(.headline)
                                Spacer()
                                Text("×\(group.count)").font(.subheadline.bold()).foregroundStyle(.orange)
                            }
                            if !group.sampleDetail.isEmpty {
                                Text(group.sampleDetail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle(L10n.text("拉取失败原因"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(L10n.text("完成")) { dismiss() }
            }
        }
    }
}

private struct CloudFetchMediaPickerView: View {
    @EnvironmentObject private var model: HarborModel
    @ObservedObject private var fetcher = CloudOriginalFetcher.shared
    @ObservedObject private var scanner = LocalAvailabilityScanner.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Set<String> = []

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    private var cloudOnlyAssets: [PHAsset] {
        model.library.assets.filter { scanner.isLocalCached($0) != true }
    }

    var body: some View {
        Group {
            if cloudOnlyAssets.isEmpty {
                ContentUnavailableView(
                    L10n.text("没有未下载的 iCloud 媒体"),
                    systemImage: "checkmark.icloud",
                    description: Text(L10n.text("图库中所有可见项目的原图均已在本地。"))
                )
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 2) {
                        ForEach(cloudOnlyAssets, id: \.localIdentifier) { asset in
                            let isPicked = draft.contains(asset.localIdentifier)
                            CloudFetchPickerCell(
                                asset: asset,
                                manager: model.library.images,
                                isPicked: isPicked
                            ) {
                                if isPicked { draft.remove(asset.localIdentifier) }
                                else { draft.insert(asset.localIdentifier) }
                            }
                        }
                    }
                    .padding(2)
                }
            }
        }
        .navigationTitle(L10n.text("选择要拉取的媒体"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let validCloudIDs = Set(cloudOnlyAssets.map(\.localIdentifier))
            draft = fetcher.selectedAssetIDs.intersection(validCloudIDs)
            scanner.scheduleScan(assets: model.library.assets, revision: model.library.revision)
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L10n.text("取消")) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(L10n.text("完成")) {
                    fetcher.selectedAssetIDs = draft
                    dismiss()
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button(L10n.text("全选未下载")) {
                    draft = Set(cloudOnlyAssets.map(\.localIdentifier))
                }.disabled(cloudOnlyAssets.isEmpty)
                Spacer()
                Text(L10n.text("已选 {0} 项", [String(draft.count)]))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.text("清空选择")) {
                    draft.removeAll()
                }.disabled(draft.isEmpty)
            }
        }
    }
}

private struct CloudFetchPickerCell: View {
    let asset: PHAsset
    let manager: PHCachingImageManager
    let isPicked: Bool
    let onTap: () -> Void
    @State private var image: UIImage?

    var body: some View {
        Button(action: onTap) {
            Color(uiColor: .secondarySystemBackground)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .clipped()
                .overlay(alignment: .topLeading) {
                    Image(systemName: "icloud.and.arrow.down")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(4)
                        .background(.black.opacity(0.45), in: Circle())
                        .padding(5)
                }
                .overlay(alignment: .topTrailing) {
                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isPicked ? .blue : .white)
                        .shadow(radius: 2)
                        .padding(5)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: asset.localIdentifier) {
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            manager.requestImage(for: asset, targetSize: CGSize(width: 240, height: 240), contentMode: .aspectFill, options: options) { value, _ in
                if let value {
                    DispatchQueue.main.async { self.image = value }
                }
            }
        }
    }
}
