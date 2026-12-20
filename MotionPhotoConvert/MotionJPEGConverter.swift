import Foundation
import Photos
import AVFoundation
import UIKit
import CoreImage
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

    /// 将任意静态图片文件编码为物理摆正的高质量 JPEG，完整保留拍摄时间/GPS/相机参数
    func encodeOrientedJPEGData(from photoURL: URL) throws -> Data {
        return try autoreleasepool {
            guard let imageSource = CGImageSourceCreateWithURL(photoURL as CFURL, nil),
                  let rawProperties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [String: Any],
                  let sourceCGImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                throw ConversionError.conversionFailed
            }

            let rawOrientation = (rawProperties[kCGImagePropertyOrientation as String] as? Int)
                ?? ((rawProperties[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[kCGImagePropertyTIFFOrientation as String] as? Int)
                ?? 1

            let orientedCGImage: CGImage
            if rawOrientation != 1, let rotated = Self.bakeOrientation(sourceCGImage, exifOrientation: rawOrientation) {
                orientedCGImage = rotated
            } else {
                orientedCGImage = sourceCGImage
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

            var finalProperties = rawProperties
            finalProperties[kCGImageDestinationLossyCompressionQuality as String] = 1.0
            // 像素已经物理摆正，所有方向标签统一归 1，防止二次旋转
            finalProperties[kCGImagePropertyOrientation as String] = 1
            if var tiff = finalProperties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
                tiff[kCGImagePropertyTIFFOrientation as String] = 1
                finalProperties[kCGImagePropertyTIFFDictionary as String] = tiff
            }
            // 更新尺寸属性匹配旋转后像素宽高
            finalProperties[kCGImagePropertyPixelWidth as String] = orientedCGImage.width
            finalProperties[kCGImagePropertyPixelHeight as String] = orientedCGImage.height
            if var exif = finalProperties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
                exif[kCGImagePropertyExifPixelXDimension as String] = orientedCGImage.width
                exif[kCGImagePropertyExifPixelYDimension as String] = orientedCGImage.height
                finalProperties[kCGImagePropertyExifDictionary as String] = exif
            }

            CGImageDestinationAddImage(destination, orientedCGImage, finalProperties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw ConversionError.conversionFailed
            }

            return mutableData as Data
        }
    }

    /// 按 EXIF Orientation (1...8) 将像素物理旋转到直立状态，保留原色彩空间（如 Display P3）
    private static func bakeOrientation(_ cgImage: CGImage, exifOrientation: Int) -> CGImage? {
        guard (2...8).contains(exifOrientation) else { return cgImage }
        let ciImage = CIImage(cgImage: cgImage).oriented(forExifOrientation: Int32(exifOrientation))
        let colorSpace = cgImage.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let context = CIContext(options: [.workingColorSpace: colorSpace, .outputColorSpace: colorSpace])
        return context.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: colorSpace)
    }

    func buildMotionJPEGData(photoURL: URL, videoURL: URL) async throws -> Data {
        // 1. 单次编码成物理摆正的高质量 JPEG，完整保留拍摄时间/GPS/机型
        let encodedJPEGData = try encodeOrientedJPEGData(from: photoURL)

        // 2. 无损封装视频数据为 MP4
        let videoData = try await processVideoForMotionJPEG(from: videoURL)

        // 3. 将小米 0x8897=1 直接合并写入原图唯一的 EXIF 段（不制造双 EXIF），并写入 XMP MicroVideoOffset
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
    
    /// 合并单 EXIF（把小米 Tag 0x8897=1 写进原图唯一 EXIF 段，完整保留拍摄时间/GPS/机型/方向）并插入 XMP MicroVideoOffset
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

        let stripped = stripXmpSegments(from: jpegData)
        guard stripped.count >= 2 else { return stripped }

        // 优先将 0x8897=1 直接合并写入原图唯一的 EXIF 段，并紧随其后插入 XMP
        if let merged = mergeXiaomiExifTagAndXmp(in: stripped, xmpSegment: xmpSegment) {
            return merged
        }

        // 极端兜底：仅当原图完全无 EXIF 段时才创建最小 EXIF 段
        let fallbackExif = makeMinimalXiaomiExifSegment()
        var newData = Data()
        newData.reserveCapacity(stripped.count + fallbackExif.count + xmpSegment.count)
        newData.append(stripped.prefix(2))
        newData.append(fallbackExif)
        newData.append(xmpSegment)
        newData.append(stripped.dropFirst(2))
        return newData
    }

    /// 定位 JPEG 中原有的唯一 EXIF APP1 段，原地向其 ExifIFD 合并追加小米 Tag 0x8897=1，并紧贴其后插入 XMP 段
    private func mergeXiaomiExifTagAndXmp(in jpeg: Data, xmpSegment: Data) -> Data? {
        let exifHeader = Array("Exif\0\0".utf8)
        guard jpeg.count > 4, jpeg[0] == 0xFF, jpeg[1] == 0xD8 else { return nil }

        var index = 2
        while index + 3 < jpeg.count {
            guard jpeg[index] == 0xFF else { return nil }
            let marker = jpeg[index + 1]
            if marker == 0xDA || marker == 0xD9 { return nil }
            if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) {
                index += 2
                continue
            }

            let segLen = Int(jpeg[index + 2]) << 8 | Int(jpeg[index + 3])
            let segEnd = index + 2 + segLen
            guard segLen >= 2, segEnd <= jpeg.count else { return nil }

            let payloadStart = index + 4
            if marker == 0xE1,
               payloadStart + 6 <= segEnd,
               jpeg[payloadStart..<(payloadStart + 6)].elementsEqual(exifHeader) {
                let tiffData = Data(jpeg[(payloadStart + 6)..<segEnd])
                guard let patchedTiff = patchTiffAddExifTag8897(tiffData),
                      2 + 6 + patchedTiff.count <= 0xFFFF else {
                    return nil
                }
                let newSegLen = 2 + 6 + patchedTiff.count
                var output = Data()
                output.reserveCapacity(jpeg.count + (patchedTiff.count - tiffData.count) + xmpSegment.count)
                output.append(jpeg[0..<index])
                output.append(contentsOf: [0xFF, 0xE1, UInt8(newSegLen >> 8), UInt8(newSegLen & 0xFF)])
                output.append(contentsOf: exifHeader)
                output.append(patchedTiff)
                output.append(xmpSegment)
                output.append(jpeg[segEnd...])
                return output
            }

            index = segEnd
        }
        return nil
    }

    /// 在不破坏原 TIFF 内部任何偏移的前提下，于末尾追加新 ExifIFD 表（含原全部条目 + Tag 0x8897=1）并改写 IFD0 的 0x8769 指针
    private func patchTiffAddExifTag8897(_ tiff: Data) -> Data? {
        guard tiff.count >= 8 else { return nil }
        let isBigEndian: Bool
        if tiff[0] == 0x4D && tiff[1] == 0x4D {
            isBigEndian = true
        } else if tiff[0] == 0x49 && tiff[1] == 0x49 {
            isBigEndian = false
        } else {
            return nil
        }

        func readU16(_ buf: Data, _ off: Int) -> UInt16 {
            if isBigEndian {
                return (UInt16(buf[off]) << 8) | UInt16(buf[off + 1])
            } else {
                return UInt16(buf[off]) | (UInt16(buf[off + 1]) << 8)
            }
        }
        func readU32(_ buf: Data, _ off: Int) -> UInt32 {
            if isBigEndian {
                return (UInt32(buf[off]) << 24) | (UInt32(buf[off + 1]) << 16)
                    | (UInt32(buf[off + 2]) << 8) | UInt32(buf[off + 3])
            } else {
                return UInt32(buf[off]) | (UInt32(buf[off + 1]) << 8)
                    | (UInt32(buf[off + 2]) << 16) | (UInt32(buf[off + 3]) << 24)
            }
        }
        func writeU16(_ buf: inout Data, _ val: UInt16) {
            if isBigEndian {
                buf.append(UInt8(val >> 8))
                buf.append(UInt8(val & 0xFF))
            } else {
                buf.append(UInt8(val & 0xFF))
                buf.append(UInt8(val >> 8))
            }
        }
        func writeU32(_ buf: inout Data, _ val: UInt32) {
            if isBigEndian {
                buf.append(contentsOf: [
                    UInt8((val >> 24) & 0xFF), UInt8((val >> 16) & 0xFF),
                    UInt8((val >> 8) & 0xFF), UInt8(val & 0xFF)
                ])
            } else {
                buf.append(contentsOf: [
                    UInt8(val & 0xFF), UInt8((val >> 8) & 0xFF),
                    UInt8((val >> 16) & 0xFF), UInt8((val >> 24) & 0xFF)
                ])
            }
        }
        func patchU32(_ buf: inout Data, at off: Int, _ val: UInt32) {
            if isBigEndian {
                buf[off] = UInt8((val >> 24) & 0xFF)
                buf[off + 1] = UInt8((val >> 16) & 0xFF)
                buf[off + 2] = UInt8((val >> 8) & 0xFF)
                buf[off + 3] = UInt8(val & 0xFF)
            } else {
                buf[off] = UInt8(val & 0xFF)
                buf[off + 1] = UInt8((val >> 8) & 0xFF)
                buf[off + 2] = UInt8((val >> 16) & 0xFF)
                buf[off + 3] = UInt8((val >> 24) & 0xFF)
            }
        }

        guard readU16(tiff, 2) == 42 else { return nil }
        let ifd0Offset = Int(readU32(tiff, 4))
        guard ifd0Offset >= 8, ifd0Offset + 2 <= tiff.count else { return nil }

        let ifd0Count = Int(readU16(tiff, ifd0Offset))
        let ifd0End = ifd0Offset + 2 + ifd0Count * 12 + 4
        guard ifd0End <= tiff.count else { return nil }

        // 构造 Tag 0x8897 (TYPE=BYTE(1), COUNT=1, VALUE=1) 的 12 字节条目
        var tag8897Entry = Data()
        writeU16(&tag8897Entry, 0x8897)
        writeU16(&tag8897Entry, 1) // BYTE
        writeU32(&tag8897Entry, 1) // count = 1
        tag8897Entry.append(contentsOf: [0x01, 0x00, 0x00, 0x00]) // inline value = 1

        // 查找 IFD0 中的 ExifIFD 指针 (Tag 0x8769)
        var exifPointerEntryOffset: Int?
        var oldExifIFDOffset: Int?
        for i in 0..<ifd0Count {
            let entryOff = ifd0Offset + 2 + i * 12
            let tag = readU16(tiff, entryOff)
            if tag == 0x8769 {
                exifPointerEntryOffset = entryOff
                oldExifIFDOffset = Int(readU32(tiff, entryOff + 8))
                break
            }
        }

        var patched = tiff
        // 4 字节对齐新写入区
        while patched.count % 2 != 0 { patched.append(0) }

        if let ptrOff = exifPointerEntryOffset,
           let oldExifOff = oldExifIFDOffset,
           oldExifOff >= 8, oldExifOff + 2 <= tiff.count {
            let oldExifCount = Int(readU16(tiff, oldExifOff))
            let oldExifEnd = oldExifOff + 2 + oldExifCount * 12 + 4
            guard oldExifEnd <= tiff.count else { return nil }

            var entries: [(tag: UInt16, raw: Data)] = []
            entries.reserveCapacity(oldExifCount + 1)
            for i in 0..<oldExifCount {
                let eOff = oldExifOff + 2 + i * 12
                let t = readU16(tiff, eOff)
                if t == 0x8897 { continue } // 去重替换为最新值
                entries.append((t, Data(tiff[eOff..<(eOff + 12)])))
            }
            entries.append((0x8897, tag8897Entry))
            entries.sort { $0.tag < $1.tag }

            let nextIFD = readU32(tiff, oldExifOff + 2 + oldExifCount * 12)
            let newExifOff = UInt32(patched.count)

            writeU16(&patched, UInt16(entries.count))
            for entry in entries {
                patched.append(entry.raw)
            }
            writeU32(&patched, nextIFD)

            // 将 IFD0 中 0x8769 指针更新为新 ExifIFD 偏移量
            patchU32(&patched, at: ptrOff + 8, newExifOff)
            return patched
        } else {
            // 原图 IFD0 没有 ExifIFD 指针：在末尾同时新建 IFD0（复制原条目+0x8769）与 ExifIFD（含 0x8897）
            let newExifOff = UInt32(patched.count)
            writeU16(&patched, 1)
            patched.append(tag8897Entry)
            writeU32(&patched, 0)

            var exifPtrEntry = Data()
            writeU16(&exifPtrEntry, 0x8769)
            writeU16(&exifPtrEntry, 4) // LONG
            writeU32(&exifPtrEntry, 1)
            writeU32(&exifPtrEntry, newExifOff)

            var ifd0Entries: [(tag: UInt16, raw: Data)] = []
            for i in 0..<ifd0Count {
                let eOff = ifd0Offset + 2 + i * 12
                let t = readU16(tiff, eOff)
                if t == 0x8769 { continue }
                ifd0Entries.append((t, Data(tiff[eOff..<(eOff + 12)])))
            }
            ifd0Entries.append((0x8769, exifPtrEntry))
            ifd0Entries.sort { $0.tag < $1.tag }

            let nextIFD0 = readU32(tiff, ifd0Offset + 2 + ifd0Count * 12)
            let newIFD0Off = UInt32(patched.count)
            writeU16(&patched, UInt16(ifd0Entries.count))
            for entry in ifd0Entries {
                patched.append(entry.raw)
            }
            writeU32(&patched, nextIFD0)

            patchU32(&patched, at: 4, newIFD0Off)
            return patched
        }
    }

    private func makeMinimalXiaomiExifSegment() -> Data {
        var exifData = Data()
        exifData.append(contentsOf: [0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08])
        exifData.append(contentsOf: [0x00, 0x01])
        exifData.append(contentsOf: [0x87, 0x69, 0x00, 0x04, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x1A])
        exifData.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        exifData.append(contentsOf: [0x00, 0x01])
        exifData.append(contentsOf: [0x88, 0x97, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00])
        exifData.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        var exifSegment = Data([0xFF, 0xE1])
        let exifLength = 2 + 6 + exifData.count
        exifSegment.append(contentsOf: [UInt8(exifLength >> 8), UInt8(exifLength & 0xFF)])
        exifSegment.append(Data("Exif\0\0".utf8))
        exifSegment.append(exifData)
        return exifSegment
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
