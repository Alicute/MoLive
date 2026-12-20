import Foundation
import UIKit
import PhotosUI
import SwiftUI

enum ConvertMode: String, CaseIterable {
    case motionJPEGToLive
    case liveToMotionJPEG

    var title: String {
        switch self {
        case .motionJPEGToLive:
            return "小米实况 → iPhone"
        case .liveToMotionJPEG:
            return "iPhone 导出 → 小米/电脑"
        }
    }
}

enum MediaEntryKind: String, Equatable {
    case livePhoto
    case staticPhoto
    case video
}

enum EntryFilter: String, CaseIterable, Identifiable {
    case all
    case liveOnly
    case staticOnly
    case videoOnly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "全部"
        case .liveOnly: return "实况"
        case .staticOnly: return "非实况静态"
        case .videoOnly: return "视频"
        }
    }
}

enum SelectedPhotoSource: Equatable {
    case photoLibrary(item: PhotosPickerItem, assetIdentifier: String?)
    case file(url: URL)
}

struct SelectedPhotoEntry: Identifiable, Equatable {
    let id: String
    let source: SelectedPhotoSource
    let displayName: String?
    let kind: MediaEntryKind
    let duration: TimeInterval?
}

@MainActor
class ConversionState: ObservableObject {
    @Published var selectedItems: [PhotosPickerItem] = []
    @Published var selectedEntries: [SelectedPhotoEntry] = []
    @Published var activeFilter: EntryFilter = .all
    @Published var isConverting = false
    @Published var conversionProgress: Double = 0
    @Published var conversionStatusText: String = ""
    @Published var convertMode: ConvertMode = {
        if let raw = UserDefaults.standard.string(forKey: "molive.convertMode"),
           let saved = ConvertMode(rawValue: raw) {
            return saved
        }
        return .liveToMotionJPEG
    }() {
        didSet {
            UserDefaults.standard.set(convertMode.rawValue, forKey: "molive.convertMode")
        }
    }

    /// 启用局域网直传时，是否同时在 iPhone 本地“文件”保留副本（默认关闭，0 本地存储占用）
    @Published var saveLocalCopyWhenSending: Bool = false

    /// 非实况静态 HEIC 照片是否自动转为 JPG（默认关闭：原图无损直传，速度快且保留 HDR）
    @Published var convertStaticHeicToJpeg: Bool = UserDefaults.standard.bool(forKey: "molive.convertStaticHeicToJpeg") {
        didSet {
            UserDefaults.standard.set(convertStaticHeicToJpeg, forKey: "molive.convertStaticHeicToJpeg")
        }
    }

    var liveCount: Int { selectedEntries.filter { $0.kind == .livePhoto }.count }
    var staticCount: Int { selectedEntries.filter { $0.kind == .staticPhoto }.count }
    var videoCount: Int { selectedEntries.filter { $0.kind == .video }.count }

    var filteredEntries: [SelectedPhotoEntry] {
        switch activeFilter {
        case .all:
            return selectedEntries
        case .liveOnly:
            return selectedEntries.filter { $0.kind == .livePhoto }
        case .staticOnly:
            return selectedEntries.filter { $0.kind == .staticPhoto }
        case .videoOnly:
            return selectedEntries.filter { $0.kind == .video }
        }
    }

    func reset() {
        cleanupTempFiles()
        selectedItems.removeAll()
        selectedEntries.removeAll()
        activeFilter = .all
        conversionProgress = 0
        conversionStatusText = ""
        isConverting = false
    }

    func removeEntry(id: String) {
        guard let index = selectedEntries.firstIndex(where: { $0.id == id }) else { return }
        let entry = selectedEntries.remove(at: index)
        switch entry.source {
        case .file(let url):
            try? FileManager.default.removeItem(at: url)
        case .photoLibrary(let item, _):
            if let itemIndex = selectedItems.firstIndex(of: item) {
                selectedItems.remove(at: itemIndex)
            }
        }
    }

    func cleanupTempFiles() {
        for entry in selectedEntries {
            if case .file(let url) = entry.source {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
