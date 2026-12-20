import SwiftUI
import PhotosUI
import Photos
import ImageIO

struct PhotoPickerView: View {
    @ObservedObject var conversionState: ConversionState
    @Binding var showingPhotoPicker: Bool
    @Binding var showingFileImporter: Bool

    var body: some View {
        VStack(spacing: 10) {
            if conversionState.selectedEntries.isEmpty {
                ContentUnavailableView {
                    Label("没有选择媒体", systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text(conversionState.convertMode == .liveToMotionJPEG
                         ? "支持直接全选实况、普通静态图和视频，导出时自动识别分流"
                         : "点击下方按钮从相册或文件选择小米动态照片")
                }
            } else {
                VStack(spacing: 8) {
                    HStack {
                        Text(summaryText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button("清空", role: .destructive) {
                            conversionState.reset()
                        }
                        .font(.subheadline)
                        .disabled(conversionState.isConverting)
                    }
                    .padding(.horizontal)

                    if conversionState.convertMode == .liveToMotionJPEG {
                        filterBar
                    }
                }

                let displayed = conversionState.filteredEntries
                if displayed.isEmpty {
                    ContentUnavailableView {
                        Label("当前筛选下没有内容", systemImage: "line.3.horizontal.decrease.circle")
                    } description: {
                        Text("可点击上方「全部」查看已选内容")
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: [
                            GridItem(.adaptive(minimum: 92), spacing: 8)
                        ], spacing: 8) {
                            ForEach(displayed) { entry in
                                PhotoThumbnailCell(entry: entry, isDisabled: conversionState.isConverting) {
                                    conversionState.removeEntry(id: entry.id)
                                }
                            }
                        }
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                    }
                }
            }

            HStack(spacing: 12) {
                Button(action: {
                    showingPhotoPicker = true
                }) {
                    Label(conversionState.convertMode == .liveToMotionJPEG ? "从相册全选（实况/静态/视频）" : "从相册选择",
                          systemImage: "photo.on.rectangle")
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

    private var summaryText: String {
        let total = conversionState.selectedEntries.count
        guard conversionState.convertMode == .liveToMotionJPEG else {
            return "已选 \(total) 张"
        }
        var parts: [String] = []
        if conversionState.liveCount > 0 { parts.append("实况 \(conversionState.liveCount)") }
        if conversionState.staticCount > 0 { parts.append("静态 \(conversionState.staticCount)") }
        if conversionState.videoCount > 0 { parts.append("视频 \(conversionState.videoCount)") }
        let detail = parts.isEmpty ? "" : "（\(parts.joined(separator: " · "))）"
        return "共 \(total) 项\(detail)"
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(.all, count: conversionState.selectedEntries.count)
                if conversionState.liveCount > 0 {
                    filterChip(.liveOnly, count: conversionState.liveCount)
                }
                if conversionState.staticCount > 0 {
                    filterChip(.staticOnly, count: conversionState.staticCount)
                }
                if conversionState.videoCount > 0 {
                    filterChip(.videoOnly, count: conversionState.videoCount)
                }
            }
            .padding(.horizontal)
        }
    }

    private func filterChip(_ filter: EntryFilter, count: Int) -> some View {
        let isSelected = conversionState.activeFilter == filter
        return Button {
            conversionState.activeFilter = filter
        } label: {
            Text("\(filter.label) \(count)")
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isSelected ? Color.blue : Color(.secondarySystemBackground))
                .foregroundStyle(isSelected ? .white : .primary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(conversionState.isConverting)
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
        .overlay(alignment: .bottomLeading) {
            kindBadge
        }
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

    @ViewBuilder
    private var kindBadge: some View {
        switch entry.kind {
        case .livePhoto:
            HStack(spacing: 2) {
                Image(systemName: "livephoto")
                Text("LIVE")
            }
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color.black.opacity(0.55))
            .clipShape(Capsule())
            .padding(4)
        case .video:
            HStack(spacing: 2) {
                Image(systemName: "video.fill")
                if let duration = entry.duration {
                    Text(Self.formatDuration(duration))
                }
            }
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color.black.opacity(0.55))
            .clipShape(Capsule())
            .padding(4)
        case .staticPhoto:
            EmptyView()
        }
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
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
