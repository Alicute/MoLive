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
                    VStack(spacing: 14) {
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
                            .disabled(conversionState.selectedEntries.isEmpty || conversionState.isConverting)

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
                    saveLocalCopy: $conversionState.saveLocalCopyWhenSending
                )
            }
            .photosPicker(
                isPresented: $showingPhotoPicker,
                selection: $conversionState.selectedItems,
                maxSelectionCount: nil,
                matching: conversionState.convertMode == .motionJPEGToLive ? .images : .livePhotos,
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
        if conversionState.convertMode == .liveToMotionJPEG, localSend.hasSelectedDevices {
            let count = localSend.selectedDevices.count
            return conversionState.saveLocalCopyWhenSending
                ? "转换并直传(\(count)台)+存本地"
                : "转换并直传(\(count)台 · 0落盘)"
        }
        return "开始转换"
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
                             ? "转换后直传目标设备，并同时存本机文件"
                             : "转换后直接推送，本机不占存储空间")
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

    /// 选图后瞬间建立轻量索引，不再全量拉取原图 Data 解码，500 张实况秒开显示
    private func syncSelectedPhotoLibraryItems(_ items: [PhotosPickerItem]) {
        guard permissionManager.photoLibraryPermissionStatus == .authorized
                || permissionManager.photoLibraryPermissionStatus == .limited else {
            return
        }

        // 保留已有的文件导入项，更新相册项
        let fileEntries = conversionState.selectedEntries.filter {
            if case .file = $0.source { return true }
            return false
        }

        let libraryEntries: [SelectedPhotoEntry] = items.enumerated().map { index, item in
            let stableID = item.itemIdentifier ?? "picker_\(index)"
            return SelectedPhotoEntry(
                id: stableID,
                source: .photoLibrary(item: item, assetIdentifier: item.itemIdentifier),
                displayName: nil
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
                    displayName: url.lastPathComponent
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
        let entries = conversionState.selectedEntries
        guard !entries.isEmpty else { return }

        conversionState.isConverting = true
        conversionState.conversionProgress = 0
        conversionState.conversionStatusText = "准备中..."

        // 批量转换/直传期间保持屏幕常亮，防止锁屏导致局域网 Socket 中断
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
            var failedIDs = Set<String>()

            for (index, entry) in entries.enumerated() {
                if Task.isCancelled { break }
                conversionState.conversionStatusText = "转换中 \(index + 1)/\(entries.count)..."
                do {
                    let tempURL = try await materializeMotionJPEGFile(for: entry)
                    defer { try? FileManager.default.removeItem(at: tempURL) }
                    try await MotionJPEGToLiveConverter.shared.convert(from: tempURL, albumTitle: folderName)
                    savedCount += 1
                } catch {
                    failedIDs.insert(entry.id)
                    failures.append(error.localizedDescription)
                }
                conversionState.conversionProgress = Double(index + 1) / Double(entries.count)
            }

            pruneSucceededEntries(keepingFailedIDs: failedIDs)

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

            // 发送前先探活选中设备，刷新最新协议/在线状态
            if shouldSendLAN {
                conversionState.conversionStatusText = "正在连接目标设备..."
                await localSend.refreshSavedDevices()
            }
            let activeTargets = localSend.selectedDevices

            var successCount = 0
            var failures: [String] = []
            var succeededIDs = Set<String>()
            var cancelled = false

            for (index, entry) in entries.enumerated() {
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                guard case .photoLibrary(let item, _) = entry.source else { continue }

                let baseName = originalBaseName(for: item)
                let fileName = "\(baseName).jpg"

                do {
                    conversionState.conversionStatusText = "[\(index + 1)/\(entries.count)] 转换 \(fileName)"
                    let motionData = try await LiveToMotionJPEGConverter.shared.convertToData(from: item)

                    if shouldSendLAN {
                        let targetNames = activeTargets.map(\.alias).joined(separator: ", ")
                        conversionState.conversionStatusText = "[\(index + 1)/\(entries.count)] 发送 \(fileName) → \(targetNames)"

                        try await withThrowingTaskGroup(of: Void.self) { group in
                            for device in activeTargets {
                                group.addTask {
                                    try await localSend.sendFile(data: motionData, fileName: fileName, to: device)
                                }
                            }
                            try await group.waitForAll()
                        }
                    }

                    if shouldSaveLocal {
                        try saveDataToDocuments(motionData, baseName: baseName, folder: folderName)
                    }

                    successCount += 1
                    succeededIDs.insert(entry.id)
                } catch {
                    failures.append("\(fileName): \(error.localizedDescription)")
                }

                conversionState.conversionProgress = Double(index + 1) / Double(entries.count)
            }

            removeSucceededEntries(succeededIDs)

            showingAlert = true
            let prefix = cancelled ? "已手动停止。" : ""
            if failures.isEmpty {
                if shouldSendLAN {
                    let targetNames = activeTargets.map(\.alias).joined(separator: "、")
                    let localNote = shouldSaveLocal ? "，并同时保存到本机「\(outputFolderName)/\(folderName)」" : "（本机 0 落盘）"
                    alertMessage = "\(prefix)成功转换并直传 \(successCount) 张至「\(targetNames)」\(localNote)。"
                } else {
                    alertMessage = "\(prefix)已转换 \(successCount) 张，保存在「文件 → 我的 iPhone → \(outputFolderName)/\(folderName)」。"
                }
            } else {
                alertMessage = "\(prefix)成功 \(successCount) 张，失败 \(failures.count) 张（列表已仅保留失败项，可直接重试）。\n首条错误：\(failures[0])"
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

    private func pruneSucceededEntries(keepingFailedIDs failedIDs: Set<String>) {
        if failedIDs.isEmpty {
            conversionState.reset()
        } else {
            let kept = conversionState.selectedEntries.filter { failedIDs.contains($0.id) }
            conversionState.selectedEntries = kept
            conversionState.selectedItems = kept.compactMap {
                if case .photoLibrary(let item, _) = $0.source { return item }
                return nil
            }
        }
    }

    /// MotionJPEG → Live 模式：转换阶段按需取出原始文件，避免选图阶段占满磁盘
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

    private func originalBaseName(for item: PhotosPickerItem) -> String {
        if let identifier = item.itemIdentifier,
           let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
           let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) {
            return (resource.originalFilename as NSString).deletingPathExtension
        }
        return "MVIMG_\(UUID().uuidString.prefix(8))"
    }

    private func saveDataToDocuments(_ data: Data, baseName: String, folder: String) throws {
        let fileManager = FileManager.default
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documents.appendingPathComponent(folder, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        var destination = directory.appendingPathComponent(baseName).appendingPathExtension("jpg")
        var suffix = 1
        while fileManager.fileExists(atPath: destination.path) {
            destination = directory.appendingPathComponent("\(baseName)-\(suffix)").appendingPathExtension("jpg")
            suffix += 1
        }
        try data.write(to: destination, options: [.atomic])
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(PermissionManager())
    }
}
