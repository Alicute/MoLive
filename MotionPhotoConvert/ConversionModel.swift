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
            return "Motion JPEG → Live Photo"
        case .liveToMotionJPEG:
            return "Live Photo → Motion JPEG"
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
}

@MainActor
class ConversionState: ObservableObject {
    @Published var selectedItems: [PhotosPickerItem] = []
    @Published var selectedEntries: [SelectedPhotoEntry] = []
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

    func reset() {
        cleanupTempFiles()
        selectedItems.removeAll()
        selectedEntries.removeAll()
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
