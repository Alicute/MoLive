import Foundation
import Photos
import AVFoundation
import UIKit
import UniformTypeIdentifiers

extension Converter {
    func convertMotionJPEGToLivePhoto(from url: URL, albumTitle: String? = nil) async throws -> PHLivePhoto {
        print("开始转换动态照片...")
        
        let data = try Data(contentsOf: url)
        print("成功读取文件数据，大小：\(data.count) 字节")
        
        let tempDirectory = try createTempDirectory(prefix: "MotionJPEGConvert")
        let tempPhotoURL = tempDirectory.appendingPathComponent("photo").appendingPathExtension("jpg")
        let tempVideoURL = tempDirectory.appendingPathComponent("video").appendingPathExtension("mov")
        let processedVideoURL = tempDirectory.appendingPathComponent("processed_video").appendingPathExtension("mov")
        
        defer {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        
        try await separateImageAndVideo(from: data, photoURL: tempPhotoURL, videoURL: tempVideoURL)
        
        let videoData = try Data(contentsOf: tempVideoURL)
        _ = try await processVideo(from: videoData, to: processedVideoURL)
        
        let livePhoto = try await createLivePhoto(photoURL: tempPhotoURL, videoURL: processedVideoURL)
        try await saveLivePhotoToLibrary(photoURL: tempPhotoURL, videoURL: processedVideoURL, albumTitle: albumTitle)
        
        return livePhoto
    }
    
    func buildMotionJPEGData(photoURL: URL, videoURL: URL) async throws -> Data {
        // 1. 单次编码成高质量 JPEG 到内存（消除原先的二次编解码和多次磁盘读写）
        let encodedJPEGData: Data = try autoreleasepool {
            guard let imageSource = CGImageSourceCreateWithURL(photoURL as CFURL, nil),
                  let imageProperties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [String: Any],
                  let imageRef = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                throw ConversionError.conversionFailed
            }

            let mutableData = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                mutableData as CFMutableData,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                throw ConversionError.conversionFailed
            }

            var finalProperties = imageProperties
            finalProperties[kCGImageDestinationLossyCompressionQuality as String] = 1.0

            CGImageDestinationAddImage(destination, imageRef, finalProperties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw ConversionError.conversionFailed
            }

            return mutableData as Data
        }

        // 2. 处理视频数据为 MP4
        let videoData = try await processVideoForMotionJPEG(from: videoURL)

        // 3. 在内存中剥离原有 XMP 并注入小米 EXIF + XMP，随后拼接视频
        var finalData = injectXiaomiMetadata(into: encodedJPEGData, offset: videoData.count)
        finalData.append(videoData)
        return finalData
    }

    func convertLivePhotoToMotionJPEG(from livePhoto: PHLivePhoto) async throws -> URL {
        print("开始转换 Live Photo...")

        let tempDirectory = try createTempDirectory(prefix: "LivePhotoConvert")
        let outputURL = tempDirectory.appendingPathComponent("MVIMG_\(UUID().uuidString)").appendingPathExtension("jpg")

        do {
            let (photoURL, videoURL) = try await getLivePhotoResources(from: livePhoto)
            defer {
                try? FileManager.default.removeItem(at: photoURL.deletingLastPathComponent())
            }

            let finalData = try await buildMotionJPEGData(photoURL: photoURL, videoURL: videoURL)
            try finalData.write(to: outputURL, options: [.atomic])
            return outputURL
        } catch {
            try? FileManager.default.removeItem(at: tempDirectory)
            throw error
        }
    }
    
    private func separateImageAndVideo(from data: Data, photoURL: URL, videoURL: URL) async throws {
        print("开始分离图片和视频数据...")
        
        guard data.count >= 2 && data[0] == 0xFF && data[1] == 0xD8 else {
            throw ConversionError.invalidInput
        }
        
        var imageEndIndex = 0
        var i = 2
        var segments: [(start: Int, length: Int)] = []
        
        while i < data.count - 1 {
            guard data[i] == 0xFF else {
                i += 1
                continue
            }
            
            let marker = data[i + 1]
            
            if marker == 0xD9 {
                imageEndIndex = i + 2
                break
            }
            
            if marker == 0xD8 {
                i += 2
                continue
            }
            
            if marker >= 0xE0 && marker <= 0xEF ||
               marker == 0xFE ||
               marker == 0xDB ||
               marker == 0xC0 || marker == 0xC2 ||
               marker == 0xC4 {
                if i + 3 < data.count {
                    let length = Int(data[i + 2]) << 8 | Int(data[i + 3])
                    segments.append((start: i, length: length + 2))
                    i += length + 2
                    continue
                }
            }
            
            i += 1
        }
        
        guard imageEndIndex > 0 else {
            throw ConversionError.invalidInput
        }
        
        let imageData = data.prefix(imageEndIndex)
        
        if let image = UIImage(data: imageData) {
            print("验证图片成功，尺寸：\(image.size)")
        } else {
            let imageSource = CGImageSourceCreateWithData(imageData as CFData, nil)
            if let imageSource = imageSource,
               let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                let image = UIImage(cgImage: cgImage)
                print("通过CGImageSource验证图片成功，尺寸：\(image.size)")
            } else {
                throw ConversionError.invalidInput
            }
        }
        
        let videoStartIndex = try findVideoStart(in: data, after: imageEndIndex)
        let videoData = data.suffix(from: videoStartIndex)
        
        try imageData.write(to: photoURL, options: [.atomic])
        try videoData.write(to: videoURL, options: [.atomic])
    }
    
    // 定位追加在 JPEG 之后的视频起点：优先用 XMP 里的偏移量，失败再扫描 MP4/MOV 的 box 头
    private func findVideoStart(in data: Data, after imageEndIndex: Int) throws -> Int {
        if let offset = microVideoOffset(in: data) {
            let candidate = data.count - offset
            if candidate > imageEndIndex, isVideoBox(at: candidate, in: data) {
                return candidate
            }
        }
        
        var index = imageEndIndex
        while index + 8 <= data.count {
            if isVideoBox(at: index, in: data) {
                return index
            }
            index += 1
        }
        
        throw ConversionError.invalidInput
    }
    
    // ISO BMFF 的 box 头：4 字节长度 + 4 字节类型
    private func isVideoBox(at index: Int, in data: Data) -> Bool {
        guard index + 8 <= data.count else { return false }
        let boxTypes = ["ftyp", "moov", "mdat", "wide", "free", "skip", "styp", "uuid"]
        let fourCC = String(decoding: data[(index + 4)..<(index + 8)], as: UTF8.self)
        guard boxTypes.contains(fourCC) else { return false }
        
        let size = Int(data[index]) << 24 | Int(data[index + 1]) << 16
            | Int(data[index + 2]) << 8 | Int(data[index + 3])
        return size == 0 || size == 1 || size >= 8
    }
    
    // 解析 GCamera/Camera 命名空间下的 MicroVideoOffset（视频起点距文件末尾的字节数）
    private func microVideoOffset(in data: Data) -> Int? {
        let head = data.prefix(min(data.count, 1 << 20))
        guard let text = String(data: head, encoding: .isoLatin1) else { return nil }
        
        for key in ["GCamera:MicroVideoOffset", "Camera:MicroVideoOffset"] {
            guard let range = text.range(of: key) else { continue }
            let tail = text[range.upperBound...]
            guard let start = tail.firstIndex(where: { $0.isASCII && $0.isNumber }) else { continue }
            
            var digits = ""
            for character in tail[start...] {
                guard character.isASCII, character.isNumber else { break }
                digits.append(character)
            }
            if let value = Int(digits), value > 0 {
                return value
            }
        }
        return nil
    }
    
    /// 在内存中为 JPEG 注入小米动态照片 EXIF 0x8897 和 XMP MicroVideoOffset，不进行二次图片重编码
    private func injectXiaomiMetadata(into jpegData: Data, offset: Int) -> Data {
        let xmpString = """
        <?xpacket begin="﻿" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Adobe XMP Core 5.1.0">
           <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about=""
                    xmlns:GCamera="http://ns.google.com/photos/1.0/camera/">
                 <GCamera:MicroVideo>1</GCamera:MicroVideo>
                 <GCamera:MicroVideoVersion>1</GCamera:MicroVideoVersion>
                 <GCamera:MicroVideoOffset>\(offset)</GCamera:MicroVideoOffset>
              </rdf:Description>
           </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """

        let xmpIdentifierData = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        let xmpData = Data(xmpString.utf8)
        let xmpSegmentLength = xmpIdentifierData.count + xmpData.count + 2

        var xmpSegment = Data([0xFF, 0xE1])
        xmpSegment.append(UInt8(xmpSegmentLength >> 8))
        xmpSegment.append(UInt8(xmpSegmentLength & 0xFF))
        xmpSegment.append(xmpIdentifierData)
        xmpSegment.append(xmpData)

        // 创建小米标识 EXIF 段 (Tag 0x8897 = 1)
        var exifData = Data()
        exifData.append(contentsOf: [0x4D, 0x4D]) // MM
        exifData.append(contentsOf: [0x00, 0x2A]) // TIFF
        let ifd0Offset: UInt32 = 8
        exifData.append(contentsOf: [
            UInt8(ifd0Offset >> 24), UInt8(ifd0Offset >> 16), UInt8(ifd0Offset >> 8), UInt8(ifd0Offset)
        ])
        let exifIFDOffset: UInt32 = 26
        exifData.append(contentsOf: [0x00, 0x01])
        exifData.append(contentsOf: [0x87, 0x69, 0x00, 0x04, 0x00, 0x00, 0x00, 0x01])
        exifData.append(contentsOf: [
            UInt8(exifIFDOffset >> 24), UInt8(exifIFDOffset >> 16), UInt8(exifIFDOffset >> 8), UInt8(exifIFDOffset)
        ])
        exifData.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        exifData.append(contentsOf: [0x00, 0x01])
        exifData.append(contentsOf: [0x88, 0x97, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00])
        exifData.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        var exifSegment = Data([0xFF, 0xE1])
        let exifLength = 2 + 6 + exifData.count
        exifSegment.append(contentsOf: [UInt8(exifLength >> 8), UInt8(exifLength & 0xFF)])
        exifSegment.append(Data("Exif\0\0".utf8))
        exifSegment.append(exifData)

        var stripped = stripXmpSegments(from: jpegData)
        guard stripped.count >= 2 else { return stripped }

        let jpegHeader = stripped.prefix(2)
        stripped.removeFirst(2)

        var newData = Data()
        newData.reserveCapacity(jpegHeader.count + exifSegment.count + xmpSegment.count + stripped.count)
        newData.append(jpegHeader)
        newData.append(exifSegment)
        newData.append(xmpSegment)
        newData.append(stripped)
        return newData
    }
    
    // 移除 JPEG 里已有的 APP1 XMP 段（原图可能自带 Apple XMP），其余段原样保留
    private func stripXmpSegments(from input: Data) -> Data {
        let xmpIdentifier = Array("http://ns.adobe.com/xap/1.0/\0".utf8)
        guard input.count > 4, input[0] == 0xFF, input[1] == 0xD8 else { return input }
        
        var output = Data()
        output.reserveCapacity(input.count)
        output.append(contentsOf: [0xFF, 0xD8])
        var index = 2
        
        while index + 1 < input.count {
            guard input[index] == 0xFF else {
                output.append(input[index])
                index += 1
                continue
            }
            
            let marker = input[index + 1]
            
            if marker == 0xDA || marker == 0xD9 {
                output.append(input[index...])
                return output
            }
            
            if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) {
                output.append(contentsOf: [0xFF, marker])
                index += 2
                continue
            }
            
            guard index + 3 < input.count else {
                output.append(input[index...])
                return output
            }
            let length = Int(input[index + 2]) << 8 | Int(input[index + 3])
            let end = index + 2 + length
            guard length >= 2, end <= input.count else {
                output.append(input[index...])
                return output
            }
            
            let identifierEnd = index + 4 + xmpIdentifier.count
            let isXmp = marker == 0xE1
                && identifierEnd <= end
                && input[(index + 4)..<identifierEnd].elementsEqual(xmpIdentifier)
            if !isXmp {
                output.append(input[index..<end])
            }
            index = end
        }
        
        if index < input.count {
            output.append(input[index...])
        }
        return output
    }
}
