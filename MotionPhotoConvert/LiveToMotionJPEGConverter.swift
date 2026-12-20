import Foundation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum ExportedMediaContent {
    case memory(Data)
    case temporaryFile(URL)
}

struct ExportedMediaPayload {
    let content: ExportedMediaContent
    let fileName: String
    let mimeType: String
    let creationDate: Date?

    func cleanup() {
        if case .temporaryFile(let url) = content {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }
}

class LiveToMotionJPEGConverter {
    static let shared = LiveToMotionJPEGConverter()
    private init() {}

    /// 智能分流导出：
    /// - 实况照片：转成小米实况 JPG（单 EXIF + 像素摆正 + 无损 MP4）
    /// - 普通静态图：默认原图无损直传（可选将 HEIC 转为高质量摆正 JPG）
    /// - 视频：导出临时原画质文件，供流式直传（不把大视频读进内存）
    func exportEntry(
        _ entry: SelectedPhotoEntry,
        convertStaticHeicToJpeg: Bool
    ) async throws -> ExportedMediaPayload {
        guard case .photoLibrary(let item, let assetIdentifier) = entry.source else {
            throw ConversionError.invalidInput
        }

        let asset: PHAsset? = assetIdentifier.flatMap {
            PHAsset.fetchAssets(withLocalIdentifiers: [$0], options: nil).firstObject
        }
        let creationDate = asset?.creationDate

        switch entry.kind {
        case .livePhoto:
            let baseName = Self.baseFileName(for: asset, isVideo: false, fallbackPrefix: "MVIMG", creationDate: creationDate)
            let data = try await convertToData(from: item)
            return ExportedMediaPayload(
                content: .memory(data),
                fileName: "\(baseName).jpg",
                mimeType: "image/jpeg",
                creationDate: creationDate
            )

        case .staticPhoto:
            return try await exportStaticPhoto(
                item: item,
                asset: asset,
                convertHeicToJpeg: convertStaticHeicToJpeg
            )

        case .video:
            return try await exportVideo(item: item, asset: asset)
        }
    }

    /// 优先通过 PHAssetResource 直接读取原图和配对视频并组装小米实况字节流
    func convertToData(from item: PhotosPickerItem) async throws -> Data {
        if let identifier = item.itemIdentifier {
            do {
                let (photoURL, videoURL) = try await Converter.shared.getLivePhotoResources(fromAssetIdentifier: identifier)
                defer { try? FileManager.default.removeItem(at: photoURL.deletingLastPathComponent()) }
                return try await Converter.shared.buildMotionJPEGData(photoURL: photoURL, videoURL: videoURL)
            } catch {
                // 若受限于系统权限，回退到 PHLivePhoto 路径
            }
        }

        guard let livePhoto = try await item.loadTransferable(type: PHLivePhoto.self) else {
            throw NSError(domain: "PhotoConverterError",
                          code: 1002,
                          userInfo: [NSLocalizedDescriptionKey: "无法加载 Live Photo"])
        }

        let (photoURL, videoURL) = try await Converter.shared.getLivePhotoResources(from: livePhoto)
        defer { try? FileManager.default.removeItem(at: photoURL.deletingLastPathComponent()) }
        return try await Converter.shared.buildMotionJPEGData(photoURL: photoURL, videoURL: videoURL)
    }

    func convert(from item: PhotosPickerItem) async throws -> URL {
        let data = try await convertToData(from: item)
        let tempDirectory = try Converter.shared.createTempDirectory(prefix: "LivePhotoConvert")
        let outputURL = tempDirectory
            .appendingPathComponent("MVIMG_\(UUID().uuidString)")
            .appendingPathExtension("jpg")
        try data.write(to: outputURL, options: [.atomic])
        return outputURL
    }

    // MARK: - Private helpers

    private func exportStaticPhoto(
        item: PhotosPickerItem,
        asset: PHAsset?,
        convertHeicToJpeg: Bool
    ) async throws -> ExportedMediaPayload {
        let creationDate = asset?.creationDate

        if let asset,
           let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .fullSizePhoto })
            ?? PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) {
            // 文件内容优先导出编辑成片，但文件名基名始终从原始 .photo 资源取真实编号，彻底避免 FullSizeRender
            let baseName = Self.baseFileName(for: asset, isVideo: false, fallbackPrefix: "IMG", creationDate: creationDate)
            let rawExt = (resource.originalFilename as NSString).pathExtension.lowercased()
            let normalizedExt = (rawExt == "jpeg" || rawExt.isEmpty) ? "jpg" : rawExt
            let tempDir = try Converter.shared.createTempDirectory(prefix: "StaticPhotoExport")
            let rawURL = tempDir.appendingPathComponent("\(baseName).\(normalizedExt)")

            do {
                try await writeAssetResource(resource, to: rawURL)
                let isHeic = normalizedExt == "heic" || normalizedExt == "heif"
                if convertHeicToJpeg && isHeic {
                    defer { try? FileManager.default.removeItem(at: tempDir) }
                    let jpgData = try Converter.shared.encodeOrientedJPEGData(from: rawURL)
                    return ExportedMediaPayload(
                        content: .memory(jpgData),
                        fileName: "\(baseName).jpg",
                        mimeType: "image/jpeg",
                        creationDate: creationDate
                    )
                }

                return ExportedMediaPayload(
                    content: .temporaryFile(rawURL),
                    fileName: "\(baseName).\(normalizedExt)",
                    mimeType: Self.mimeType(forExtension: normalizedExt),
                    creationDate: creationDate
                )
            } catch {
                try? FileManager.default.removeItem(at: tempDir)
                throw error
            }
        }

        // 兜底：无 PHAsset 时直接读 Data
        guard let data = try await item.loadTransferable(type: Data.self) else {
            throw ConversionError.invalidInput
        }
        let ext = item.supportedContentTypes.first?.preferredFilenameExtension?.lowercased() ?? "jpg"
        let baseName = "IMG_\(UUID().uuidString.prefix(8))"
        return ExportedMediaPayload(
            content: .memory(data),
            fileName: "\(baseName).\(ext)",
            mimeType: Self.mimeType(forExtension: ext),
            creationDate: creationDate
        )
    }

    private func exportVideo(
        item: PhotosPickerItem,
        asset: PHAsset?
    ) async throws -> ExportedMediaPayload {
        let creationDate = asset?.creationDate

        if let asset,
           let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .fullSizeVideo })
            ?? PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video }) {
            let baseName = Self.baseFileName(for: asset, isVideo: true, fallbackPrefix: "VID", creationDate: creationDate)
            let rawExt = (resource.originalFilename as NSString).pathExtension.lowercased()
            let ext = rawExt.isEmpty ? "mov" : rawExt
            let finalName = "\(baseName).\(ext)"
            let tempDir = try Converter.shared.createTempDirectory(prefix: "VideoExport")
            let videoURL = tempDir.appendingPathComponent(finalName)

            do {
                try await writeAssetResource(resource, to: videoURL)
                return ExportedMediaPayload(
                    content: .temporaryFile(videoURL),
                    fileName: finalName,
                    mimeType: Self.mimeType(forExtension: ext.isEmpty ? "mov" : ext),
                    creationDate: creationDate
                )
            } catch {
                try? FileManager.default.removeItem(at: tempDir)
                throw error
            }
        }

        guard let data = try await item.loadTransferable(type: Data.self) else {
            throw ConversionError.invalidInput
        }
        let tempDir = try Converter.shared.createTempDirectory(prefix: "VideoExport")
        let finalName = "VID_\(UUID().uuidString.prefix(8)).mov"
        let videoURL = tempDir.appendingPathComponent(finalName)
        try data.write(to: videoURL, options: [.atomic])
        return ExportedMediaPayload(
            content: .temporaryFile(videoURL),
            fileName: finalName,
            mimeType: "video/quicktime",
            creationDate: creationDate
        )
    }

    private func writeAssetResource(_ resource: PHAssetResource, to targetURL: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            try? FileManager.default.removeItem(at: targetURL)
            PHAssetResourceManager.default().writeData(for: resource, toFile: targetURL, options: options) { err in
                if let err {
                    continuation.resume(throwing: err)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private static func baseFileName(
        for asset: PHAsset?,
        isVideo: Bool,
        fallbackPrefix: String,
        creationDate: Date?
    ) -> String {
        if let asset {
            let resources = PHAssetResource.assetResources(for: asset)
            let primaryType: PHAssetResourceType = isVideo ? .video : .photo
            let candidates = [
                resources.first(where: { $0.type == primaryType }),
                resources.first
            ].compactMap { $0 }

            for resource in candidates {
                let base = (resource.originalFilename as NSString).deletingPathExtension
                if !base.isEmpty && !base.lowercased().hasPrefix("fullsizerender") {
                    return base
                }
            }
        }

        if let creationDate {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            return "\(fallbackPrefix)_\(formatter.string(from: creationDate))"
        }

        return "\(fallbackPrefix)_\(UUID().uuidString.prefix(8))"
    }

    private static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "dng": return "image/x-adobe-dng"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        default: return "application/octet-stream"
        }
    }
}
