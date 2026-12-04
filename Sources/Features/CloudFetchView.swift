import SwiftUI
import Photos

struct CloudFetchView: View {
    @ObservedObject private var language = LanguagePreferences.shared
    @EnvironmentObject private var model: HarborModel
    @ObservedObject private var scanner = LocalAvailabilityScanner.shared
    @ObservedObject private var fetcher = CloudOriginalFetcher.shared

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
                        }.disabled(scanner.cloudOnlyCount == 0 && fetcher.totalCount == 0)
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
