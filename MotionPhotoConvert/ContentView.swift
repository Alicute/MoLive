//
//  ContentView.swift
//  MotionJPEGConvert
//
//  Created by 李龙宇 on 2024/12/3.
//

import SwiftUI
import PhotosUI
import Photos
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var permissionManager: PermissionManager
    @StateObject private var conversionState = ConversionState()
    @StateObject private var localSend = LocalSendManager.shared
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var showingLocalSendSheet = false
    @State private var showingAlert = false
    @State private var alertMessage = ""
    @State private var activeTask: Task<Void, Never>?

    var body: some View {
        NavigationView {
            Group {
                if permissionManager.photoLibraryPermissionStatus == .notDetermined {
                    PermissionRequestView()
                } else if permissionManager.photoLibraryPermissionStatus == .denied {
                    PermissionDeniedView()
                } else {
                    VStack(spacing: 12) {
                        Picker("转换模式", selection: $conversionState.convertMode) {
                            Text(ConvertMode.liveToMotionJPEG.title).tag(ConvertMode.liveToMotionJPEG)
                            Text(ConvertMode.motionJPEGToLive.title).tag(ConvertMode.motionJPEGToLive)
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .disabled(conversionState.isConverting)
                        .onChange(of: conversionState.convertMode) { _, _ in
                            conversionState.reset()
                        }

                        if conversionState.convertMode == .liveToMotionJPEG {
                            localSendTargetBar
                        }

                        PhotoPickerView(
                            conversionState: conversionState,
                            showingPhotoPicker: $showingPhotoPicker,
                            showingFileImporter: $showingFileImporter
                        )

                        if conversionState.isConverting {
                            VStack(spacing: 6) {
                                ProgressView(value: conversionState.conversionProgress)
                                HStack {
                                    Text(conversionState.conversionStatusText.isEmpty
                                         ? "处理中... \(Int(conversionState.conversionProgress * 100))%"
                                         : conversionState.conversionStatusText)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(Int(conversionState.conversionProgress * 100))%")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal)
                        }

                        HStack(spacing: 12) {
                            Button(action: {
                                activeTask = Task {
                                    await convertPhotos()
                                }
                            }) {
                                Label(actionButtonTitle, systemImage: actionButtonIcon)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                            .disabled(conversionState.filteredEntries.isEmpty || conversionState.isConverting)

                            if conversionState.isConverting {
                                Button(role: .destructive) {
                                    activeTask?.cancel()
                                } label: {
                                    Text("停止")
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                    }
                }
            }
            .navigationTitle("MoLive")
            .alert("提示", isPresented: $showingAlert) {
                Button("确定", role: .cancel) { }
            } message: {
                Text(alertMessage)
            }
            .sheet(isPresented: $showingLocalSendSheet) {
                LocalSendDeviceSheet(
                    manager: localSend,
                    saveLocalCopy: $conversionState.saveLocalCopyWhenSending,
                    convertStaticHeicToJpeg: $conversionState.convertStaticHeicToJpeg
                )
            }
            .photosPicker(
                isPresented: $showingPhotoPicker,
                selection: $conversionState.selectedItems,
                maxSelectionCount: nil,
                matching: conversionState.convertMode == .motionJPEGToLive
                    ? .images
                    : .any(of: [.images, .videos]),
                photoLibrary: .shared()
            )
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.image],
                allowsMultipleSelection: true
            ) { result in
                Task {
                    await handleFileImport(result)
                }
            }
            .onChange(of: conversionState.selectedItems) { _, newItems in
                syncSelectedPhotoLibraryItems(newItems)
            }
            .task {
                await localSend.refreshSavedDevices()
            }
        }
    }

    private var actionButtonTitle: String {
        let countToProcess = conversionState.filteredEntries.count
        let countSuffix = countToProcess > 0 ? " \(countToProcess)项" : ""
        if conversionState.convertMode == .liveToMotionJPEG, localSend.hasSelectedDevices {
            let devCount = localSend.selectedDevices.count
            return conversionState.saveLocalCopyWhenSending
                ? "处理并直传\(countSuffix)（\(devCount)台+本地）"
                : "处理并直传\(countSuffix)（\(devCount)台 · 0落盘）"
        }
        return "开始转换\(countSuffix)"
    }

    private var actionButtonIcon: String {
        if conversionState.convertMode == .liveToMotionJPEG, localSend.hasSelectedDevices {
            return "paperplane.fill"
        }
        return "arrow.triangle.2.circlepath"
    }

    private var localSendTargetBar: some View {
        Button {
            showingLocalSendSheet = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: localSend.hasSelectedDevices ? "wifi.circle.fill" : "folder.fill")
                    .font(.title3)
                    .foregroundStyle(localSend.hasSelectedDevices ? .green : .blue)

                VStack(alignment: .leading, spacing: 2) {
                    if localSend.hasSelectedDevices {
                        let names = localSend.selectedDevices.map(\.alias).joined(separator: "、")
                        Text("局域网直传：\(names)")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(conversionState.saveLocalCopyWhenSending
                             ? "实况转小米动态、静态/视频自动分流，并存本机"
                             : "实况转小米动态、静态/视频自动分流，本机 0 落盘")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("输出目标：仅保存到本机“文件”")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text("点击配置 LocalSend 局域网直传（小米 / Windows）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .disabled(conversionState.isConverting)
        .padding(.horizontal)
    }

    /// 选图后批量一次性查询 PHAsset 元信息（毫秒级识别实况/静态/视频），不预加载任何原图数据
    private func syncSelectedPhotoLibraryItems(_ items: [PhotosPickerItem]) {
        guard permissionManager.photoLibraryPermissionStatus == .authorized
                || permissionManager.photoLibraryPermissionStatus == .limited else {
            return
        }

        let fileEntries = conversionState.selectedEntries.filter {
            if case .file = $0.source { return true }
            return false
        }

        // 批量查一次 PHAsset，几百张耗时仅 2~5ms
        let identifiers = items.compactMap(\.itemIdentifier)
        var assetMap: [String: PHAsset] = [:]
        if !identifiers.isEmpty {
            let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
            fetchResult.enumerateObjects { asset, _, _ in
                assetMap[asset.localIdentifier] = asset
            }
        }

        let libraryEntries: [SelectedPhotoEntry] = items.enumerated().map { index, item in
            let stableID = item.itemIdentifier ?? "picker_\(index)"
            let asset = item.itemIdentifier.flatMap { assetMap[$0] }
            let kind: MediaEntryKind
            let duration: TimeInterval?

            if let asset {
                if asset.mediaType == .video {
                    kind = .video
                    duration = asset.duration
                } else if asset.mediaSubtypes.contains(.photoLive) {
                    kind = .livePhoto
                    duration = nil
                } else {
                    kind = .staticPhoto
                    duration = nil
                }
            } else if item.supportedContentTypes.contains(where: { $0.conforms(to: .livePhoto) }) {
                kind = .livePhoto
                duration = nil
            } else if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) || $0.conforms(to: .video) }) {
                kind = .video
                duration = nil
            } else {
                kind = .staticPhoto
                duration = nil
            }

            return SelectedPhotoEntry(
                id: stableID,
                source: .photoLibrary(item: item, assetIdentifier: item.itemIdentifier),
                displayName: nil,
                kind: kind,
                duration: duration
            )
        }

        conversionState.selectedEntries = libraryEntries + fileEntries
    }

    private func handleFileImport(_ result: Result<[URL], Error>) async {
        switch result {
        case .success(let urls):
            await loadFiles(from: urls)
        case .failure(let error):
            showingAlert = true
            alertMessage = "导入文件失败：\(error.localizedDescription)"
        }
    }

    private func loadFiles(from urls: [URL]) async {
        var newEntries: [SelectedPhotoEntry] = []

        for url in urls {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

            let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(ext)
            do {
                try FileManager.default.copyItem(at: url, to: tempURL)
                newEntries.append(SelectedPhotoEntry(
                    id: "file_\(tempURL.lastPathComponent)",
                    source: .file(url: tempURL),
                    displayName: url.lastPathComponent,
                    kind: .staticPhoto,
                    duration: nil
                ))
            } catch {
                print("复制文件失败：\(error.localizedDescription)")
            }
        }

        let libraryEntries = conversionState.selectedEntries.filter {
            if case .photoLibrary = $0.source { return true }
            return false
        }
        conversionState.selectedEntries = libraryEntries + newEntries
    }

    private func convertPhotos() async {
        let entries = conversionState.filteredEntries
        guard !entries.isEmpty else { return }

        conversionState.isConverting = true
        conversionState.conversionProgress = 0
        conversionState.conversionStatusText = "准备中..."

        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            conversionState.isConverting = false
            conversionState.conversionStatusText = ""
            activeTask = nil
        }

        let folderName = hourStamp()

        switch conversionState.convertMode {
        case .motionJPEGToLive:
            var savedCount = 0
            var failures: [String] = []
            var succeededIDs = Set<String>()

            for (index, entry) in entries.enumerated() {
                if Task.isCancelled { break }
                conversionState.conversionStatusText = "转换中 \(index + 1)/\(entries.count)..."
                do {
                    let tempURL = try await materializeMotionJPEGFile(for: entry)
                    defer { try? FileManager.default.removeItem(at: tempURL) }
                    try await MotionJPEGToLiveConverter.shared.convert(from: tempURL, albumTitle: folderName)
                    savedCount += 1
                    succeededIDs.insert(entry.id)
                } catch {
                    failures.append(error.localizedDescription)
                }
                conversionState.conversionProgress = Double(index + 1) / Double(entries.count)
            }

            removeSucceededEntries(succeededIDs)

            showingAlert = true
            if failures.isEmpty {
                alertMessage = "已转换 \(savedCount) 张，Live Photo 已存入相册相簿「\(folderName)」。"
            } else {
                alertMessage = "成功 \(savedCount) 张，失败 \(failures.count) 张（已保留失败项方便重试）。\n\(failures[0])"
            }

        case .liveToMotionJPEG:
            let targetDevices = localSend.selectedDevices
            let shouldSendLAN = !targetDevices.isEmpty
            let shouldSaveLocal = !shouldSendLAN || conversionState.saveLocalCopyWhenSending
            let convertStaticHeic = conversionState.convertStaticHeicToJpeg

            if shouldSendLAN {
                conversionState.conversionStatusText = "正在连接目标设备..."
                await localSend.refreshSavedDevices()
            }
            let activeTargets = localSend.selectedDevices

            var liveDone = 0
            var staticDone = 0
            var videoDone = 0
            var failures: [String] = []
            var succeededIDs = Set<String>()
            var cancelled = false

            for (index, entry) in entries.enumerated() {
                if Task.isCancelled {
                    cancelled = true
                    break
                }

                let actionLabel: String
                switch entry.kind {
                case .livePhoto: actionLabel = "转换实况"
                case .staticPhoto: actionLabel = convertStaticHeic ? "处理静态图" : "读取原图"
                case .video: actionLabel = "准备视频"
                }

                do {
                    conversionState.conversionStatusText = "[\(index + 1)/\(entries.count)] \(actionLabel)..."
                    let payload = try await LiveToMotionJPEGConverter.shared.exportEntry(
                        entry,
                        convertStaticHeicToJpeg: convertStaticHeic
                    )
                    defer { payload.cleanup() }

                    if shouldSendLAN {
                        let targetNames = activeTargets.map(\.alias).joined(separator: ", ")
                        conversionState.conversionStatusText = "[\(index + 1)/\(entries.count)] 发送 \(payload.fileName) → \(targetNames)"

                        try await withThrowingTaskGroup(of: Void.self) { group in
                            for device in activeTargets {
                                group.addTask {
                                    try await localSend.sendPayload(payload, to: device)
                                }
                            }
                            try await group.waitForAll()
                        }
                    }

                    if shouldSaveLocal {
                        try savePayloadToDocuments(payload, folder: folderName)
                    }

                    switch entry.kind {
                    case .livePhoto: liveDone += 1
                    case .staticPhoto: staticDone += 1
                    case .video: videoDone += 1
                    }
                    succeededIDs.insert(entry.id)
                } catch {
                    failures.append(error.localizedDescription)
                }

                conversionState.conversionProgress = Double(index + 1) / Double(entries.count)
            }

            removeSucceededEntries(succeededIDs)

            let totalDone = liveDone + staticDone + videoDone
            var breakdown: [String] = []
            if liveDone > 0 { breakdown.append("实况 \(liveDone)") }
            if staticDone > 0 { breakdown.append("静态 \(staticDone)") }
            if videoDone > 0 { breakdown.append("视频 \(videoDone)") }
            let detailStr = breakdown.isEmpty ? "" : "（\(breakdown.joined(separator: " · "))）"

            showingAlert = true
            let prefix = cancelled ? "已手动停止。" : ""
            if failures.isEmpty {
                if shouldSendLAN {
                    let targetNames = activeTargets.map(\.alias).joined(separator: "、")
                    let localNote = shouldSaveLocal ? "，并同时保存到本机「\(outputFolderName)/\(folderName)」" : "（本机 0 落盘）"
                    alertMessage = "\(prefix)成功直传 \(totalDone) 项\(detailStr)至「\(targetNames)」\(localNote)。"
                } else {
                    alertMessage = "\(prefix)已导出 \(totalDone) 项\(detailStr)，保存在「文件 → 我的 iPhone → \(outputFolderName)/\(folderName)」。"
                }
            } else {
                alertMessage = "\(prefix)成功 \(totalDone) 项\(detailStr)，失败 \(failures.count) 项（已保留未完成项，可直接重试）。\n首条错误：\(failures[0])"
            }
        }
    }

    private func removeSucceededEntries(_ succeededIDs: Set<String>) {
        guard !succeededIDs.isEmpty else { return }
        let remaining = conversionState.selectedEntries.filter { !succeededIDs.contains($0.id) }
        if remaining.isEmpty {
            conversionState.reset()
        } else {
            conversionState.selectedEntries = remaining
            conversionState.selectedItems = remaining.compactMap {
                if case .photoLibrary(let item, _) = $0.source { return item }
                return nil
            }
        }
    }

    private func materializeMotionJPEGFile(for entry: SelectedPhotoEntry) async throws -> URL {
        switch entry.source {
        case .file(let url):
            return url
        case .photoLibrary(let item, let assetIdentifier):
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("jpg")
            if let assetIdentifier,
               let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject,
               let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let options = PHAssetResourceRequestOptions()
                    options.isNetworkAccessAllowed = true
                    PHAssetResourceManager.default().writeData(for: resource, toFile: tempURL, options: options) { err in
                        if let err {
                            continuation.resume(throwing: err)
                        } else {
                            continuation.resume()
                        }
                    }
                }
                return tempURL
            }
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw ConversionError.invalidInput
            }
            try data.write(to: tempURL, options: [.atomic])
            return tempURL
        }
    }

    private var outputFolderName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "MoLive"
    }

    private func hourStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMddHH"
        return formatter.string(from: Date())
    }

    private func savePayloadToDocuments(_ payload: ExportedMediaPayload, folder: String) throws {
        let fileManager = FileManager.default
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documents.appendingPathComponent(folder, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let nsName = payload.fileName as NSString
        let baseName = nsName.deletingPathExtension
        let ext = nsName.pathExtension.isEmpty ? "jpg" : nsName.pathExtension

        var destination = directory.appendingPathComponent(baseName).appendingPathExtension(ext)
        var suffix = 1
        while fileManager.fileExists(atPath: destination.path) {
            destination = directory.appendingPathComponent("\(baseName)-\(suffix)").appendingPathExtension(ext)
            suffix += 1
        }

        switch payload.content {
        case .memory(let data):
            try data.write(to: destination, options: [.atomic])
        case .temporaryFile(let sourceURL):
            try fileManager.copyItem(at: sourceURL, to: destination)
        }

        if let creationDate = payload.creationDate {
            try? fileManager.setAttributes([
                .creationDate: creationDate,
                .modificationDate: creationDate
            ], ofItemAtPath: destination.path)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(PermissionManager())
    }
}
