import SwiftUI

struct LocalSendDeviceSheet: View {
    @ObservedObject var manager: LocalSendManager
    @Binding var saveLocalCopy: Bool
    @Binding var convertStaticHeicToJpeg: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var manualIP: String = ""
    @State private var isAddingManual: Bool = false
    @State private var manualError: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Button {
                            Task { await manager.scanLAN() }
                        } label: {
                            HStack(spacing: 8) {
                                if manager.isScanning {
                                    ProgressView()
                                        .scaleEffect(0.85)
                                    Text("扫描中 \(Int(manager.scanProgress * 100))%")
                                } else {
                                    Image(systemName: "wifi.circle.fill")
                                    Text("扫描局域网 LocalSend 设备")
                                }
                            }
                        }
                        .disabled(manager.isScanning)
                    }

                    if !manager.lastScanHint.isEmpty {
                        Text(manager.lastScanHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("自动发现（可多选，支持同时发给小米和 Windows）")
                }

                Section("可用设备") {
                    if manager.devices.isEmpty {
                        Text("暂无设备，请点击上方扫描或手动输入对方 IP")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(manager.devices) { device in
                            let isSelected = manager.selectedDeviceIDs.contains(device.id)
                            Button {
                                manager.toggleSelection(for: device)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: device.systemIconName)
                                        .font(.title3)
                                        .foregroundStyle(device.isOnline ? .blue : .secondary)
                                        .frame(width: 28)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(device.alias)
                                                .font(.body)
                                                .foregroundStyle(.primary)
                                            Circle()
                                                .fill(device.isOnline ? Color.green : Color.gray.opacity(0.4))
                                                .frame(width: 8, height: 8)
                                        }
                                        Text("\(device.ip):\(device.port) · \(device.deviceModel) · \(device.protocolName.uppercased())")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(isSelected ? .green : .secondary)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    manager.removeDevice(device)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                Section("手动添加常用 IP") {
                    HStack {
                        TextField("例如 192.168.1.100（默认端口 53317）", text: $manualIP)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Button {
                            Task { await addManual() }
                        } label: {
                            if isAddingManual {
                                ProgressView()
                            } else {
                                Text("探测添加")
                            }
                        }
                        .disabled(manualIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingManual)
                    }

                    if let manualError {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(manualError)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                            HStack(spacing: 12) {
                                Button("跳过探测直接按 HTTPS 添加") {
                                    try? manager.forceAddDevice(address: manualIP, protocolName: "https")
                                    manualIP = ""
                                    self.manualError = nil
                                }
                                .font(.caption)
                                Button("按 HTTP 添加") {
                                    try? manager.forceAddDevice(address: manualIP, protocolName: "http")
                                    manualIP = ""
                                    self.manualError = nil
                                }
                                .font(.caption)
                            }
                        }
                    }
                }

                Section("传输选项") {
                    Toggle("直传时同时保存到本机“文件”", isOn: $saveLocalCopy)
                    Toggle("非实况静态 HEIC 自动转 JPG", isOn: $convertStaticHeicToJpeg)
                    Text(convertStaticHeicToJpeg
                         ? "普通 HEIC 照片会转为通用摆正 JPG 后发送（保留 EXIF/GPS）"
                         : "普通静态图按原图无损直传（速度最快、保留 HDR 与全部元数据）")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("接收端 PIN（可选）")
                        Spacer()
                        TextField("未设置留空", text: $manager.pinCode)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .frame(maxWidth: 140)
                    }
                }

                Section {
                    Label {
                        Text("建议在小米手机与 Windows 的 LocalSend 设置中开启「快速保存」，即可批量无感自动收图，无需每张手动点同意。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.blue)
                    }
                }
            }
            .navigationTitle("LocalSend 局域网直传")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await manager.refreshSavedDevices()
                if manager.devices.isEmpty {
                    await manager.scanLAN()
                }
            }
        }
    }

    private func addManual() async {
        manualError = nil
        isAddingManual = true
        defer { isAddingManual = false }
        do {
            _ = try await manager.addManualDevice(address: manualIP)
            manualIP = ""
        } catch {
            manualError = error.localizedDescription
        }
    }
}
