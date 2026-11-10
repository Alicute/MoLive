//
//  ContentView.swift
//  MotionJPEGConvert
//
//  Created by 李龙宇 on 2024/12/3.
//

import SwiftUI
import PhotosUI
import Photos

struct ContentView: View {
    @EnvironmentObject private var permissionManager: PermissionManager
    @StateObject private var conversionState = ConversionState()
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var showingAlert = false
    @State private var alertMessage = ""
    
    var body: some View {
        NavigationView {
            Group {
                if permissionManager.photoLibraryPermissionStatus == .notDetermined {
                    PermissionRequestView()
                } else if permissionManager.photoLibraryPermissionStatus == .denied {
                    PermissionDeniedView()
                } else {
                    VStack(spacing: 20) {
                        Picker("转换模式", selection: $conversionState.convertMode) {
                            Text(ConvertMode.motionJPEGToLive.title).tag(ConvertMode.motionJPEGToLive)
                            Text(ConvertMode.liveToMotionJPEG.title).tag(ConvertMode.liveToMotionJPEG)
                        }
                        .pickerStyle(.segmented)
                        .padding()
                        .onChange(of: conversionState.convertMode) { oldValue, newValue in
                            conversionState.reset()
                        }
                        
                        PhotoPickerView(
                            conversionState: conversionState,
                            showingPhotoPicker: $showingPhotoPicker,
                            showingFileImporter: $showingFileImporter
                        )
                        
                        if conversionState.isConverting {
                            ProgressView(value: conversionState.conversionProgress) {
                                Text("转换中... \(Int(conversionState.conversionProgress * 100))%")
                            }
                            .padding()
                        }
                        
                        Button(action: {
                            Task {
                                await convertPhotos()
                            }
                        }) {
                            Label("开始转换", systemImage: "arrow.triangle.2.circlepath")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.green)
                        .disabled(conversionState.selectedPhotos.isEmpty || conversionState.isConverting)
                        .padding(.horizontal)
                    }
                }
            }
            .navigationTitle("照片转换器")
            .alert("提示", isPresented: $showingAlert) {
                Button("确定", role: .cancel) { }
            } message: {
                Text(alertMessage)
            }
            .photosPicker(
                isPresented: $showingPhotoPicker,
                selection: $conversionState.selectedItems,
                maxSelectionCount: nil,
                matching: conversionState.convertMode == .motionJPEGToLive ? .images : .livePhotos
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
            .onChange(of: conversionState.selectedItems) { oldValue, newValue in
                Task {
                    await loadTransferables()
                }
            }
        }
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
        conversionState.selectedPhotos.removeAll()
        conversionState.selectedURLs.removeAll()
        
        for url in urls {
            // 文件 App 返回的是 security-scoped URL，读完立即释放；同时复制到临时目录，
            // 转换阶段就不依赖授权是否还生效
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            
            guard let data = try? Data(contentsOf: url),
                  let image = UIImage(data: data) else { continue }
            
            let thumbnail = (try? await image.byPreparingThumbnail(ofSize: CGSize(width: 300, height: 300))) ?? image
            conversionState.selectedPhotos.append(thumbnail)
            
            guard conversionState.convertMode == .motionJPEGToLive else { continue }
            
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("jpg")
            guard (try? data.write(to: tempURL)) != nil else { continue }
            conversionState.selectedURLs.append(tempURL)
        }
    }
    
    private func loadTransferables() async {
        // 检查权限
        if permissionManager.photoLibraryPermissionStatus != .authorized {
            await withCheckedContinuation { continuation in
                permissionManager.requestPhotoLibraryPermission { granted in
                    if !granted {
                        showingAlert = true
                        alertMessage = "需要相册访问权限才能继续操作。请在设置中允许访问相册。"
                        conversionState.selectedItems.removeAll()
                    }
                    continuation.resume()
                }
            }
            return
        }
        
        conversionState.selectedPhotos.removeAll()
        conversionState.selectedURLs.removeAll()
        
        for (index, item) in conversionState.selectedItems.enumerated() {
            do {
                if let data = try await item.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    // 只保留缩略图做预览，避免选中大量照片时全尺寸图占满内存
                    let thumbnail = (try? await image.byPreparingThumbnail(ofSize: CGSize(width: 300, height: 300))) ?? image
                    conversionState.selectedPhotos.append(thumbnail)
                    
                    // 只有 Motion→Live 方向需要落地文件，另一个方向批量选择时不写盘
                    if conversionState.convertMode == .motionJPEGToLive {
                        let tempURL = FileManager.default.temporaryDirectory
                            .appendingPathComponent(UUID().uuidString)
                            .appendingPathExtension("jpg")
                        try data.write(to: tempURL)
                        conversionState.selectedURLs.append(tempURL)
                    }
                    
                    // 更新进度
                    conversionState.conversionProgress = Double(index + 1) / Double(conversionState.selectedItems.count)
                }
            } catch {
                print("加载第 \(index + 1) 张图片失败：\(error.localizedDescription)")
            }
        }
        
        if conversionState.selectedPhotos.isEmpty {
            showingAlert = true
            alertMessage = "没有成功导入任何图片，请重试。"
        }
    }
    
    private func convertPhotos() async {
        conversionState.isConverting = true
        conversionState.conversionProgress = 0
        
        // 一次转换里的所有产物都归入同一个时间目录，方便按批次查找
        let folderName = hourStamp()
        
        switch conversionState.convertMode {
        case .motionJPEGToLive:
            let urls = conversionState.selectedURLs
            var savedCount = 0
            var failures: [String] = []
            
            for (index, url) in urls.enumerated() {
                do {
                    try await MotionJPEGToLiveConverter.shared.convert(from: url, albumTitle: folderName)
                    savedCount += 1
                } catch {
                    failures.append(error.localizedDescription)
                }
                try? FileManager.default.removeItem(at: url)
                conversionState.conversionProgress = Double(index + 1) / Double(max(urls.count, 1))
            }
            
            showingAlert = true
            if failures.isEmpty {
                alertMessage = "已转换 \(savedCount) 张，Live Photo 已存入相册相簿「\(folderName)」。"
            } else {
                alertMessage = "成功 \(savedCount) 张，失败 \(failures.count) 张。\n\(failures[0])"
            }
            
        case .liveToMotionJPEG:
            let items = conversionState.selectedItems
            var savedCount = 0
            var failures: [String] = []
            
            for (index, item) in items.enumerated() {
                do {
                    let tempURL = try await LiveToMotionJPEGConverter.shared.convert(from: item)
                    defer { try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent()) }
                    try saveToDocuments(tempURL, baseName: originalBaseName(for: item), folder: folderName)
                    savedCount += 1
                } catch {
                    failures.append(error.localizedDescription)
                }
                conversionState.conversionProgress = Double(index + 1) / Double(max(items.count, 1))
            }
            
            showingAlert = true
            if failures.isEmpty {
                alertMessage = "已转换 \(savedCount) 张，保存在「文件 → 我的 iPhone → \(outputFolderName)/\(folderName)」。"
            } else {
                alertMessage = "成功 \(savedCount) 张，失败 \(failures.count) 张。\n\(failures[0])"
            }
        }
        
        conversionState.isConverting = false
    }
    
    private var outputFolderName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "MoLive"
    }
    
    // 2026111009 形式的当前时间戳，用作一次转换的输出目录名
    private func hourStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMddHH"
        return formatter.string(from: Date())
    }
    
    // 优先沿用原图文件名（IMG_1234.HEIC -> IMG_1234.jpg），便于和相册对照
    private func originalBaseName(for item: PhotosPickerItem) -> String {
        if let identifier = item.itemIdentifier,
           let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
           let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) {
            return (resource.originalFilename as NSString).deletingPathExtension
        }
        return "MVIMG_\(UUID().uuidString.prefix(8))"
    }
    
    private func saveToDocuments(_ source: URL, baseName: String, folder: String) throws {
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
        try fileManager.moveItem(at: source, to: destination)
    }
    
    private func photoLibraryErrorMessage(for error: NSError) -> String {
        guard error.domain == "PHPhotosErrorDomain" else {
            return "转换失败：\(error.localizedDescription)"
        }
        switch error.code {
        case -1:
            return "保存失败。请尝试以下步骤：\n1. 删除应用重新安装\n2. 在设置中关闭相册权限再重新打开\n3. 重启设备后重试"
        case 3300:
            return "无法保存到相册，请检查存储空间是否充足"
        default:
            return "保存到相册失败：\(error.localizedDescription)"
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .previewDevice("iPhone 14 Pro")
            .environmentObject(PermissionManager())
    }
}
