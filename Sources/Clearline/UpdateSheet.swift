import AppKit
import SwiftUI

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
        case checking, current, available(ReleaseUpdate), downloading(ReleaseUpdate)
        case ready(ReleaseUpdate, URL), installing, failed(String)
    }

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .checking
    @State private var task: Task<Void, Never>?
    private let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    private var installing: Bool { if case .installing = phase { return true }; return false }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text("轻连更新").font(.title2.weight(.semibold))
                    Text("当前为第\(build)版").foregroundStyle(.secondary)
                }
            }
            Divider()
            content
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Link("GitHub 发布说明", destination: page)
                Spacer()
                buttons
            }
        }
        .padding(24).frame(width: 430)
        .interactiveDismissDisabled(installing)
        .onAppear { check() }
        .onDisappear { task?.cancel() }
    }

    private var page: URL {
        switch phase {
        case .available(let u), .downloading(let u), .ready(let u, _): return u.page
        default: return ReleaseUpdate.releases.appendingPathComponent("latest")
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .checking: progress("正在检查最新正式版…")
        case .current: Text("已是最新版本，无需更新。")
        case .available(let u):
            Text("发现第\(u.build)版").font(.headline)
            Text("完整安装包约\(ByteCountFormatter.string(fromByteCount: u.size, countStyle: .file))，包含轻连和网络组件。下载时保持连接，校验通过后再由你决定何时安装。")
        case .downloading(let u): progress("正在下载并校验第\(u.build)版…")
        case .ready(let u, _):
            Label("第\(u.build)版已通过 SHA-256 校验", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.teal).font(.headline)
            Text("请先保存工作。继续后轻连会断开连接、恢复网络设置并打开系统安装器。安装时需管理员确认。")
            Text("无需卸载。完成后重新打开轻连并连接。").foregroundStyle(.secondary)
        case .installing: progress("正在准备安装，请稍候…")
        case .failed(let message): Text(message)
        }
    }

    private func progress(_ title: String) -> some View {
        HStack(spacing: 10) { ProgressView().controlSize(.small); Text(title) }
    }

    @ViewBuilder private var buttons: some View {
        switch phase {
        case .checking, .downloading: cancel("取消")
        case .current: cancel("完成")
        case .available(let u):
            cancel("稍后")
            Button("下载更新") {
                phase = .downloading(u)
                run(fallback: .download) { .ready(u, try await ReleaseClient.download(u)) }
            }.keyboardShortcut(.defaultAction)
        case .ready(let u, let file):
            cancel("稍后")
            Button("退出并安装") {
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
