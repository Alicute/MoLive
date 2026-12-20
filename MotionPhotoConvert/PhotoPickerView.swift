import SwiftUI
import PhotosUI
import Photos
import ImageIO

struct PhotoPickerView: View {
    @ObservedObject var conversionState: ConversionState
    @Binding var showingPhotoPicker: Bool
    @Binding var showingFileImporter: Bool

    var body: some View {
        VStack(spacing: 12) {
            if conversionState.selectedEntries.isEmpty {
                ContentUnavailableView {
                    Label("没有选择照片", systemImage: "photo.on.rectangle")
                } description: {
                    Text(conversionState.convertMode == .liveToMotionJPEG
                         ? "点击下方按钮从相册选择实况照片（秒开预览）"
                         : "点击下方按钮从相册或文件选择动态照片")
                }
            } else {
                HStack {
                    Text("已选 \(conversionState.selectedEntries.count) 张")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("清空", role: .destructive) {
                        conversionState.reset()
                    }
                    .font(.subheadline)
                    .disabled(conversionState.isConverting)
                }
                .padding(.horizontal)

                ScrollView {
                    LazyVGrid(columns: [
                        GridItem(.adaptive(minimum: 92), spacing: 8)
                    ], spacing: 8) {
                        ForEach(conversionState.selectedEntries) { entry in
                            PhotoThumbnailCell(entry: entry, isDisabled: conversionState.isConverting) {
                                conversionState.removeEntry(id: entry.id)
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }
            }

            HStack(spacing: 12) {
                Button(action: {
                    showingPhotoPicker = true
                }) {
                    Label("从相册选择", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.blue)
                .disabled(conversionState.isConverting)

                if conversionState.convertMode == .motionJPEGToLive {
                    Button(action: {
                        showingFileImporter = true
                    }) {
                        Label("从文件选择", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.blue)
                    .disabled(conversionState.isConverting)
                }
            }
            .padding(.horizontal)
        }
    }
}

private struct PhotoThumbnailCell: View {
    let entry: SelectedPhotoEntry
    let isDisabled: Bool
    let onDelete: () -> Void

    @State private var thumbnail: UIImage?
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(0.12))

            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
            } else {
                ProgressView()
                    .scaleEffect(0.7)
            }
        }
        .frame(width: 96, height: 96)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .topTrailing) {
            if !isDisabled {
                Button(action: onDelete) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white, .red)
                        .background(Color.black.opacity(0.3))
                        .clipShape(Circle())
                }
                .padding(4)
            }
        }
        .shadow(radius: 1.5)
        .task(id: entry.id) {
            await loadThumbnail()
        }
        .onDisappear {
            if requestID != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(requestID)
                requestID = PHInvalidImageRequestID
            }
        }
    }

    private func loadThumbnail() async {
        guard thumbnail == nil else { return }

        switch entry.source {
        case .photoLibrary(let item, let assetIdentifier):
            if let assetIdentifier,
               let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject {
                let options = PHImageRequestOptions()
                options.deliveryMode = .opportunistic
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = true

                requestID = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: CGSize(width: 220, height: 220),
                    contentMode: .aspectFill,
                    options: options
                ) { image, _ in
                    if let image {
                        Task { @MainActor in
                            self.thumbnail = image
                        }
                    }
                }
                return
            }

            // 兜底：无 assetIdentifier 时仅对可见单元格按需加载并下采样
            if let data = try? await item.loadTransferable(type: Data.self),
               let downsampled = Self.downsampleImage(data: data, maxPixelSize: 220) {
                thumbnail = downsampled
            }

        case .file(let url):
            let downsampled = await Task.detached(priority: .utility) {
                Self.downsampleImage(url: url, maxPixelSize: 220)
            }.value
            thumbnail = downsampled
        }
    }

    private static func downsampleImage(url: URL, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else { return nil }
        return createThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private static func downsampleImage(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else { return nil }
        return createThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private static func createThumbnail(from source: CGImageSource, maxPixelSize: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
