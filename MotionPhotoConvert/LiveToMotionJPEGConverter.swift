import Foundation
import Photos
import PhotosUI
import SwiftUI

class LiveToMotionJPEGConverter {
    static let shared = LiveToMotionJPEGConverter()
    private init() {}

    /// 优先通过 PHAssetResource 直接读取原图和配对视频并组装小米实况字节流，避免落盘与重复编码
    func convertToData(from item: PhotosPickerItem) async throws -> Data {
        if let identifier = item.itemIdentifier {
            do {
                let (photoURL, videoURL) = try await Converter.shared.getLivePhotoResources(fromAssetIdentifier: identifier)
                defer { try? FileManager.default.removeItem(at: photoURL.deletingLastPathComponent()) }
                return try await Converter.shared.buildMotionJPEGData(photoURL: photoURL, videoURL: videoURL)
            } catch {
                // 若受限于权限或系统未暴露资源，回退到 PHLivePhoto 路径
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
}
