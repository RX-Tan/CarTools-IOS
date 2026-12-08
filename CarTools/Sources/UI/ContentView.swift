import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var model: CarToolsModel

    @State private var showCamera = false
    @State private var showSourceDialog = false
    @State private var pickerSource: UIImagePickerController.SourceType = .camera
    @State private var showAddressSheet = false
    @State private var showCommandSheet = false
    @State private var showFilePicker = false
    @State private var addressInput = ""
    @State private var commandInput = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 14) {
                    statusCard
                    actionList
                    logSection
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .sheet(isPresented: $showCamera) {
            CameraPicker(sourceType: pickerSource) { image in
                showCamera = false
                if let image = image {
                    model.handleCaptured(image)
                }
            }
        }
        .sheet(isPresented: $showAddressSheet) {
            inputSheet(title: "手动地址",
                       hint: "例如 fe80::1 或 192.168.43.1:5555",
                       text: $addressInput,
                       confirmTitle: "连接") {
                showAddressSheet = false
                if !addressInput.isEmpty {
                    UserDefaults.standard.set(addressInput, forKey: "last_address")
                    model.connect(addresses: [addressInput])
                }
            }
        }
        .sheet(isPresented: $showCommandSheet) {
            inputSheet(title: "手动指令",
                       hint: "在车机 shell 中执行",
                       text: $commandInput,
                       confirmTitle: "执行") {
                showCommandSheet = false
                model.runCommand(commandInput)
            }
        }
        .fileImporter(isPresented: $showFilePicker,
                      allowedContentTypes: apkTypes,
                      allowsMultipleSelection: false) { result in
            handlePicked(result)
        }
        .confirmationDialog("识别 IPv6", isPresented: $showSourceDialog, titleVisibility: .visible) {
            Button("拍照") {
                pickerSource = .camera
                showCamera = true
            }
            Button("从相册选择") {
                pickerSource = .photoLibrary
                showCamera = true
            }
            Button("取消", role: .cancel) { }
        }
        .alert(isPresented: Binding(get: { model.alertMessage != nil },
                                    set: { if !$0 { model.alertMessage = nil } })) {
            Alert(title: Text("提示"),
                  message: Text(model.alertMessage ?? ""),
                  dismissButton: .default(Text("好")))
        }
    }

    private var apkTypes: [UTType] {
        if let type = UTType(filenameExtension: "apk") {
            return [type, .archive]
        }
        return [.archive]
    }

    // MARK: - 顶部

    private var header: some View {
        HStack {
            Text("CarTools")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.primary)
            Spacer()
            Text(model.versionText)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    // MARK: - 状态

    private var statusCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(indicatorColor)
                .frame(width: 9, height: 9)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.statusTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.primary)
                Text(model.statusDetail)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Spacer()
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private var indicatorColor: Color {
        switch model.statusKind {
        case .idle: return Color(uiColor: .tertiaryLabel)
        case .working: return .orange
        case .success: return .green
        case .failure: return .red
        }
    }

    // MARK: - 按钮

    private var actionList: some View {
        VStack(spacing: 10) {
            ActionButton(title: "连接车机",
                         tint: Color.accentColor,
                         filled: true,
                         disabled: model.busy) { model.connect() }

            ActionButton(title: "开启车机 ADB 开关",
                         tint: Color.accentColor,
                         filled: false,
                         disabled: model.busy) { model.enableAdbSwitch() }

            ActionButton(title: "拍照 / 相册识别 IPv6",
                         tint: Color.accentColor,
                         filled: false) { showSourceDialog = true }

            HStack(spacing: 10) {
                ActionButton(title: "手动指令",
                             tint: Color.accentColor,
                             filled: false) {
                    commandInput = ""
                    showCommandSheet = true
                }
                ActionButton(title: "手动地址",
                             tint: Color.accentColor,
                             filled: false) {
                    addressInput = UserDefaults.standard.string(forKey: "last_address") ?? ""
                    showAddressSheet = true
                }
            }

            ActionButton(title: "安装应用到车机",
                         tint: .green,
                         filled: false) { showFilePicker = true }
        }
    }

    // MARK: - 日志

    private var logSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text("运行日志")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
                Button("清空") { model.clearLog() }
                    .font(.system(size: 12))
                Button("复制全部") {
                    UIPasteboard.general.string = model.logText
                }
                .font(.system(size: 12))
            }

            ScrollView {
                Text(model.logText.isEmpty ? "还没有日志" : model.logText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(model.logText.isEmpty
                                     ? Color(uiColor: .tertiaryLabel) : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: 220)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .cornerRadius(12)
        }
        .padding(.bottom, 6)
    }

    private func handlePicked(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            model.install(fileURL: url)
        case .failure(let error):
            model.alertMessage = error.localizedDescription
        }
    }

    private func inputSheet(title: String,
                            hint: String,
                            text: Binding<String>,
                            confirmTitle: String,
                            onConfirm: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.system(size: 18, weight: .semibold))
                .padding(.top, 24)
            TextField(hint, text: text)
                .textFieldStyle(.roundedBorder)
                .autocapitalization(.none)
                .disableAutocorrection(true)
            HStack(spacing: 12) {
                Button("取消") { dismissSheet(title: title) }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color(uiColor: .tertiarySystemFill))
                    .cornerRadius(10)
                Button(confirmTitle, action: onConfirm)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(10)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
    }

    private func dismissSheet(title: String) {
        if title == "手动地址" {
            showAddressSheet = false
        } else {
            showCommandSheet = false
        }
    }
}

// MARK: - 按钮样式

private struct ActionButton: View {
    let title: String
    let tint: Color
    let filled: Bool
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .foregroundColor(filled ? .white : tint)
                .background(filled ? tint : Color(uiColor: .secondarySystemGroupedBackground))
                .cornerRadius(12)
        }
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }
}

// MARK: - 相机

struct CameraPicker: UIViewControllerRepresentable {
    let sourceType: UIImagePickerController.SourceType
    let onFinish: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(sourceType)
            ? sourceType : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onFinish: (UIImage?) -> Void

        init(onFinish: @escaping (UIImage?) -> Void) {
            self.onFinish = onFinish
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onFinish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onFinish(nil)
        }
    }
}
