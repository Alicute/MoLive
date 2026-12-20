import Foundation
import AVFoundation
import Photos

extension Converter {
    func processVideo(from data: Data, to outputURL: URL) async throws -> CMTime {
        print("开始处理视频数据...")
        
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("temp_\(UUID().uuidString).mov")
        print("创建临时视频文件：\(tempURL.path)")
        
        do {
            try data.write(to: tempURL)
            print("成功写入临时视频数据，大小：\(data.count) 字节")
            
            let asset = AVURLAsset(url: tempURL)
            let duration = try await asset.load(.duration)
            print("视频时长：\(CMTimeGetSeconds(duration)) 秒")
            
            guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
                throw ConversionError.videoCreationFailed
            }
            
            exportSession.outputURL = outputURL
            exportSession.outputFileType = .mov
            exportSession.shouldOptimizeForNetworkUse = true
            exportSession.timeRange = CMTimeRange(start: .zero, duration: duration)
            
            try await exportSession.export(to: outputURL, as: .mov)
            
            guard FileManager.default.fileExists(atPath: outputURL.path) else {
                throw ConversionError.videoCreationFailed
            }
            
            try? FileManager.default.removeItem(at: tempURL)
            return duration
            
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            print("视频处理失败：\(error.localizedDescription)")
            throw error
        }
    }
    
    /// 判断视频轨显示矩阵是否包含镜像/翻转（行列式 < 0）或非 90° 整数倍变换。
    /// Windows Media Foundation（如 Luma 使用的 WinRT MediaPlayer）仅支持 0°/90°/180°/270° 纯旋转，
    /// 遇到前置摄像头镜像实况产生的反射矩阵（如 (1, 0, 0, -1) 垂直翻转）会丢弃翻转导致画面倒置。
    static func needsPixelTransformBaking(_ t: CGAffineTransform) -> Bool {
        let det = t.a * t.d - t.b * t.c
        if det < 0 {
            return true
        }
        let eps: CGFloat = 0.01
        let isIdentity = abs(t.a - 1) < eps && abs(t.b) < eps && abs(t.c) < eps && abs(t.d - 1) < eps
        let isRot90    = abs(t.a) < eps && abs(t.b - 1) < eps && abs(t.c + 1) < eps && abs(t.d) < eps
        let isRot180   = abs(t.a + 1) < eps && abs(t.b) < eps && abs(t.c) < eps && abs(t.d + 1) < eps
        let isRot270   = abs(t.a) < eps && abs(t.b + 1) < eps && abs(t.c - 1) < eps && abs(t.d) < eps
        return !(isIdentity || isRot90 || isRot180 || isRot270)
    }

    func processVideoForMotionJPEG(from url: URL) async throws -> Data {
        print("开始处理视频数据用于 Motion JPEG...")
        
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        
        let tempOutputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("temp_video_\(UUID().uuidString)")
            .appendingPathExtension("mp4")
        defer { try? FileManager.default.removeItem(at: tempOutputURL) }

        if let sourceVideoTrack = videoTracks.first {
            let preferredTransform = try await sourceVideoTrack.load(.preferredTransform)
            if Self.needsPixelTransformBaking(preferredTransform) {
                print("检测到带镜像/翻转或非常规视频显示矩阵 \(preferredTransform)，执行像素级方向烘焙...")
                try await exportBakedMP4(
                    asset: asset,
                    sourceVideoTrack: sourceVideoTrack,
                    duration: duration,
                    preferredTransform: preferredTransform,
                    to: tempOutputURL
                )
                return try Data(contentsOf: tempOutputURL)
            }
        }
        
        // 纯 0°/90°/180°/270° 无翻转样本继续走无损直通封装
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw ConversionError.videoCreationFailed
        }
        
        exportSession.outputURL = tempOutputURL
        exportSession.outputFileType = .mp4
        exportSession.shouldOptimizeForNetworkUse = true
        exportSession.timeRange = CMTimeRange(start: .zero, duration: duration)
        
        try await exportSession.export(to: tempOutputURL, as: .mp4)
        return try Data(contentsOf: tempOutputURL)
    }

    /// 通过 AVMutableComposition + AVMutableVideoComposition 将包含镜像/翻转的 preferredTransform
    /// 精准烘焙进像素，保留原音轨，输出标准单位矩阵（rotation=0、无翻转）MP4
    private func exportBakedMP4(
        asset: AVURLAsset,
        sourceVideoTrack: AVAssetTrack,
        duration: CMTime,
        preferredTransform: CGAffineTransform,
        to outputURL: URL
    ) async throws {
        let naturalSize = try await sourceVideoTrack.load(.naturalSize)
        let nominalFPS = try await sourceVideoTrack.load(.nominalFrameRate)
        let fps = max(24, min(60, Int32(round(nominalFPS > 0 ? nominalFPS : 30))))

        let composition = AVMutableComposition()
        let timeRange = CMTimeRange(start: .zero, duration: duration)

        guard let compVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ConversionError.videoCreationFailed
        }
        try compVideoTrack.insertTimeRange(timeRange, of: sourceVideoTrack, at: .zero)

        // 保留音轨（若存在）
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        if let sourceAudioTrack = audioTracks.first,
           let compAudioTrack = composition.addMutableTrack(
               withMediaType: .audio,
               preferredTrackID: kCMPersistentTrackID_Invalid
           ) {
            try? compAudioTrack.insertTimeRange(timeRange, of: sourceAudioTrack, at: .zero)
        }

        // 计算变换后包围盒并平移归一化，确保无裁切、无黑边，宽高对齐偶数
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let renderWidth = max(2, Int(abs(transformedRect.width).rounded()) & ~1)
        let renderHeight = max(2, Int(abs(transformedRect.height).rounded()) & ~1)
        let renderSize = CGSize(width: renderWidth, height: renderHeight)

        let normalizedTransform = preferredTransform.concatenating(
            CGAffineTransform(translationX: -transformedRect.minX, y: -transformedRect.minY)
        )

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideoTrack)
        layerInstruction.setTransform(normalizedTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = timeRange
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: fps)
        videoComposition.instructions = [instruction]

        guard let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw ConversionError.videoCreationFailed
        }
        exportSession.videoComposition = videoComposition
        exportSession.outputFileType = .mp4
        exportSession.shouldOptimizeForNetworkUse = true
        exportSession.timeRange = timeRange

        try await exportSession.export(to: outputURL, as: .mp4)
    }
    
    func getPairedVideoURL(for photoURL: URL) async throws -> URL {
        let photoFileName = photoURL.deletingPathExtension().lastPathComponent
        let directory = photoURL.deletingLastPathComponent()
        let fileManager = FileManager.default
        let directoryContents = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        
        let videoExtensions = ["mov", "mp4"]
        for url in directoryContents {
            let fileName = url.deletingPathExtension().lastPathComponent
            let fileExtension = url.pathExtension.lowercased()
            if fileName == photoFileName && videoExtensions.contains(fileExtension) {
                return url
            }
        }
        
        throw ConversionError.invalidInput
    }
}
