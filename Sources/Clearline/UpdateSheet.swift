import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct UpdateMenuButton: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("检查更新…") {
            ClearlineAppDelegate.showMainWindow(using: openWindow)
            model.showUpdates = true
        }.disabled(!model.canCheckUpdates)
    }
}

struct UpdateSheet: View {
    enum Phase {
        case checking, inspecting, current, available(ReleaseUpdate), downloading(ReleaseUpdate)
        case ready(ReleaseUpdate, URL), installing, failed(String)
    }

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var localCopy: URL?
    @State private var selectingPackage = false
    @State private var phase: Phase = .checking
    @State private var task: Task<Void, Never>?
    private let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    private var installing: Bool { if case .installing = phase { return true }; return false }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text("检查更新").font(.title2.weight(.semibold))
                    Text("当前为第\(build)版").foregroundStyle(.secondary)
                }
            }
            Divider()
            content
                .fixedSize(horizontal: false, vertical: true)
            if canSelectLocal {
                Button("选择本地安装包…") { selectingPackage = true }
                    .buttonStyle(.link)
            }
            HStack {
                Link("GitHub 发布说明", destination: page)
                Spacer()
                buttons
            }
        }
        .padding(24).frame(width: 410).tint(.primary)
        .interactiveDismissDisabled(installing)
        .onAppear { check() }
        .fileImporter(isPresented: $selectingPackage, allowedContentTypes: [UTType(filenameExtension: "pkg") ?? .package]) { result in
            guard case let .success(source) = result else { return }
            phase = .inspecting
            run(fallback: .localInvalid) {
                let accessed = source.startAccessingSecurityScopedResource()
                defer { if accessed { source.stopAccessingSecurityScopedResource() } }
                let (update, file) = try await LocalUpdate.prepare(source, current: build)
                if Task.isCancelled { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                else { localCopy = file }
                return .ready(update, file)
            }
        }
        .onDisappear {
            task?.cancel()
            if let localCopy { try? FileManager.default.removeItem(at: localCopy.deletingLastPathComponent()) }
        }
    }

    private var canSelectLocal: Bool {
        switch phase {
        case .checking, .current, .available, .failed: return true
        default: return false
        }
    }

    private var page: URL {
        switch phase {
        case .available(let u), .downloading(let u): return u.page
        case .ready(let u, _) where !u.tag.isEmpty: return u.page
        default: return ReleaseUpdate.releases.appendingPathComponent("latest")
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .checking: progress("正在检查最新正式版…")
        case .inspecting: progress("正在检查本地安装包…")
        case .current: Text("GitHub 暂无更高的正式版。")
        case .available(let u):
            Text("发现第\(u.build)版").font(.headline)
            Text("更新大小约\(ByteCountFormatter.string(fromByteCount: u.size, countStyle: .file))。下载和校验期间保持连接，授权后会自动安装并重启。")
            Text(model.connected ? "网络会短暂中断，重启后自动恢复当前连接。" : "重启后将保持未连接。").foregroundStyle(.secondary)
        case .downloading(let u): progress("正在下载并校验第\(u.build)版…")
        case .ready(let u, _):
            Text("本地安装包 · 第\(u.build)版").font(.headline)
            Text("已核对版本和组件，未验证发布者。仅在信任来源时继续。安装包将以管理员权限运行。")
            Text(model.connected ? "授权后会短暂断网，重启后恢复当前连接。" : "更新后自动重启并保持未连接。").foregroundStyle(.secondary)
        case .installing: progress("正在准备更新，请在系统提示中授权…")
        case .failed(let message): Text(message)
        }
    }

    private func progress(_ title: String) -> some View {
        HStack(spacing: 10) { ProgressView().controlSize(.small); Text(title) }
    }

    @ViewBuilder private var buttons: some View {
        switch phase {
        case .checking, .inspecting, .downloading: cancel("取消")
        case .current: cancel("完成")
        case .available(let u):
            cancel("稍后")
            Button("立即更新") {
                phase = .downloading(u)
                run(fallback: .download) {
                    let file = try await ReleaseClient.download(u)
                    try Task.checkCancellation()
                    phase = .installing
                    try await model.installUpdate(u, file: file)
                    return .installing
                }
            }.keyboardShortcut(.defaultAction).disabled(model.busy || model.diagnosticRunning)
        case .ready(let u, let file):
            cancel("稍后")
            Button("安装此更新") {
                phase = .installing
                run(fallback: .installer) {
                    try await model.installUpdate(u, file: file)
                    return .installing
                }
            }.disabled(model.busy || model.diagnosticRunning)
        case .failed:
            cancel("关闭")
            Button("重试") { check() }.keyboardShortcut(.defaultAction)
        case .installing: EmptyView()
        }
    }

    private func cancel(_ title: String) -> some View {
        Button(title) { task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
    }
    private func check() {
        phase = .checking
        run(fallback: .unavailable) {
            if let update = try await ReleaseClient.check(current: build) { return .available(update) }
            return .current
        }
    }
    private func run(fallback: UpdateError, operation: @escaping @MainActor () async throws -> Phase) {
        task?.cancel()
        if let localCopy, !installing {
            try? FileManager.default.removeItem(at: localCopy.deletingLastPathComponent())
            self.localCopy = nil
        }
        task = Task { @MainActor in
            do {
                let next = try await operation()
                if !Task.isCancelled { phase = next }
            } catch {
                if !Task.isCancelled { phase = .failed((error as? UpdateError ?? fallback).rawValue) }
            }
        }
    }
}
