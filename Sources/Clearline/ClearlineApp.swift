import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ClearlineKit

@MainActor
final class ClearlineAppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    static let mainWindowID = "main"
    var openWindow: OpenWindowAction?

    // The menu bar and tunnel outlive the dashboard window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard let openWindow else { return true }
        Self.showMainWindow(using: openWindow)
        return false
    }

    static func showMainWindow(using openWindow: OpenWindowAction) {
        openWindow(id: mainWindowID)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main struct ClearlineApp: App {
    @NSApplicationDelegateAdaptor(ClearlineAppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel(relaunch: UpdateRelaunch.consume())
    init() {
        // A data-only command for provisioning one's own local app; it never
        // connects, changes network preferences, or prints secret contents.
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--import-profiles" {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
                guard data.count <= 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
                let incoming = try JSONDecoder().decode([Profile].self, from: data)
                guard incoming.count <= 32 else { throw CocoaError(.fileReadTooLarge) }
                var saved = try KeychainStore.load()
                for var profile in incoming where !saved.contains(where: { $0.config == profile.config }) {
                    let core = Process(); core.executableURL = CoreRPC.coreURL; core.arguments = ["validate"]
                    let input = Pipe(); core.standardInput = input; core.standardOutput = FileHandle.nullDevice; core.standardError = FileHandle.nullDevice
                    try core.run(); var request = try JSONSerialization.data(withJSONObject: ["profile": CoreRPC.dictionary(profile)]); request.append(10)
                    try input.fileHandleForWriting.write(contentsOf: request); try input.fileHandleForWriting.close(); core.waitUntilExit()
                    guard core.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
                    profile.id = UUID().uuidString; saved.append(profile)
                }
                try KeychainStore.save(saved); print("Imported \(incoming.count) profiles into this Mac's keychain."); exit(0)
            } catch { fputs("Profile import failed.\n", stderr); exit(1) }
        }
    }
    var body: some Scene {
        Window("去美国", id: ClearlineAppDelegate.mainWindowID) {
            MainView().environmentObject(model).signalWindow()
        }
        .windowResizability(.contentSize)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(after: .appInfo) {
                UpdateMenuButton().environmentObject(model)
            }
            CommandGroup(replacing: .newItem) {
                Button("导入配置…") { model.openTransfer(importing: true) }
                    .keyboardShortcut("o").disabled(model.connected || model.busy || model.loadingProfiles)
                Button("导出配置…") { model.openTransfer(importing: false) }
                    .disabled(model.profiles.isEmpty || model.busy || model.storageError)
            }
            CommandMenu("工具") {
                Button("直连域名…") { DirectDomainEditor.show() }.disabled(model.busy)
                Button("连接设置…") { model.showCloudSetup = true }.disabled(model.busy || model.loadingProfiles)
                Button("检查 DNS / UDP 隧道…") { model.showTunnelDiagnostic = true }.disabled(model.busy || model.loadingProfiles || model.packetTunnelActive)
                Button("恢复网络") { model.recover() }.disabled(model.connected || model.busy)
                Button("安装/更新网络组件…") { TunnelService.openInstaller() }.disabled(model.packetTunnelActive || model.busy || model.diagnosticRunning)
                Button("复制终端代理命令") { model.copyTerminalProxy() }.disabled(!model.connected)
            }
            CommandGroup(replacing: .appTermination) {
                Button("退出「去美国」") { model.quit() }.keyboardShortcut("q")
            }
        }
        MenuBarExtra {
            MenuContents().environmentObject(model)
        } label: {
            Image(systemName: model.connected ? "network.badge.shield.half.filled" : "network")
        }
    }
}

private struct MenuContents: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) var openWindow

    var body: some View {
        Text("去美国  \(model.statusTitle)")
        Button(model.connected || model.busy ? "断开连接" : model.primaryActionTitle) { model.performPrimaryAction() }
            .disabled(model.loadingProfiles || model.state == .disconnecting)
        Divider()
        UpdateMenuButton()
        Button("打开「去美国」") { ClearlineAppDelegate.showMainWindow(using: openWindow) }
        Divider()
        Button("退出「去美国」") { model.quit() }
    }
}

struct MainView: View {
    @EnvironmentObject var model: AppModel
    @State private var failedUpdate = ProcessInfo.processInfo.arguments.contains("--update-failed")
    @EnvironmentObject private var appDelegate: ClearlineAppDelegate
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Dashboard()
        .onAppear { appDelegate.openWindow = openWindow }
        .alert("更新未完成，已重新打开原版本。", isPresented: $failedUpdate) {
            Button("知道了", role: .cancel) {}
        }
        .sheet(isPresented: $model.showUpdates, onDismiss: model.updateSheetDidDismiss) { UpdateSheet().environmentObject(model) }
        .sheet(isPresented: $model.showImport) { ImportView().environmentObject(model) }
        .sheet(isPresented: $model.showTransfer) { TransferView(importing: model.transferImport).environmentObject(model) }
        .sheet(isPresented: $model.showCloudSetup, onDismiss: {
            if model.importAfterSetup { model.importAfterSetup = false; model.openTransfer(importing: true) }
            else if model.connectAfterSetup { model.connectAfterSetup = false; model.connect() }
        }) { ConnectionSetupView().environmentObject(model) }
        .sheet(isPresented: $model.showNetworkCheck) { NetworkCheckView().environmentObject(model) }
        .sheet(isPresented: $model.showTunnelDiagnostic) { TunnelDiagnosticView().environmentObject(model) }
        .sheet(isPresented: $model.needsTunnelApproval) {
            VStack(alignment: .leading, spacing: 16) {
                Text("安装系统隧道组件").font(.title2.weight(.semibold))
                Text("「去美国」需要配套的网络组件。请在 macOS 安装器中完成管理员认证，然后回到这里。")
                    .fixedSize(horizontal: false, vertical: true)
                Text("断开时会恢复原来的 DNS 和路由。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("稍后") { model.cancelTunnelInstallation() }
                    Spacer()
                    Button("打开安装器") { TunnelService.openInstaller() }
                    Button("安装完成，继续") { model.finishTunnelInstallation() }
                }
            }.padding(24).frame(width: 460)
        }
        .onOpenURL { url in
            guard !model.connected, !model.busy else { return }
            if url.pathExtension == "clearline" {
                model.transferFile = url; model.openTransfer(importing: true)
            } else if let data = try? Data(contentsOf: url), data.count <= 1_048_576 {
                model.importText = String(decoding: data, as: UTF8.self)
                model.importName = url.deletingPathExtension().lastPathComponent
                model.showImport = true
            }
        }
    }
}

private struct ImportView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var config = ""
    @State private var error = ""
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("导入配置").font(.system(size: 21, weight: .semibold))
            TextEditor(text: $config).font(.system(size: 11, design: .monospaced))
                .scrollContentBackground(.hidden).padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(NSColor.textBackgroundColor)))
                .frame(height: 160).accessibilityLabel("连接配置")
            if !error.isEmpty { Text(error).font(.system(size: 12)).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(working ? "正在导入…" : "导入") {
                    working = true
                    Task {
                        do { try await model.add(name: model.importName, config: config); dismiss() }
                        catch { self.error = error.localizedDescription; working = false }
                    }
                }.buttonStyle(.borderedProminent).disabled(config.isEmpty || working).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 380)
        .onAppear { config = model.importText; model.importText = "" }
    }
}

private struct TransferView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let importing: Bool
    @State private var password = ""
    @State private var confirm = ""
    @State private var error = ""
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(importing ? "导入配置" : "导出配置").font(.system(size: 21, weight: .semibold))
            SecureField(importing ? "配置密码" : "设置密码，至少 10 个字符", text: $password).textFieldStyle(.roundedBorder)
            if !importing { SecureField("再次输入密码", text: $confirm).textFieldStyle(.roundedBorder) }
            if !error.isEmpty { Text(error).font(.system(size: 12)).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(working ? "正在处理…" : importing ? "选择文件并导入…" : "导出…") { chooseFile() }
                    .buttonStyle(.borderedProminent)
                    .disabled(working || password.count < (importing ? 1 : 10) || (!importing && password != confirm))
                    .keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 340)
    }
    private func chooseFile() {
        var url: URL?
        if importing, let file = model.transferFile { url = file; model.transferFile = nil }
        else if importing {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [UTType(filenameExtension: "clearline") ?? .data]
            if panel.runModal() == .OK { url = panel.url }
        } else {
            let panel = NSSavePanel(); panel.nameFieldStringValue = "去美国配置.clearline"
            if panel.runModal() == .OK { url = panel.url }
        }
        guard let url else { return }; working = true
        Task {
            do {
                if importing { try await model.importTransfer(password: password, url: url) }
                else { try await model.export(password: password, url: url) }
                dismiss()
            } catch { self.error = error.localizedDescription; working = false }
        }
    }
}
