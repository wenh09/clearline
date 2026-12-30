import SwiftUI
import ClearlineKit

private struct ConnectionFeedbackView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var scheme
    private var accent: Color { scheme == .dark ? .mint : Color(rgb: 0x07667a) }
    private let phases: [(ConnectionProgress.Phase, String)] = [(.server, "连接服务器"), (.checking, "验证网络"), (.applying, "接入 Mac")]
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: !model.busy)) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            VStack(spacing: 8) {
                if let progress = model.connectionProgress {
                    if progress.phase == .restoring || progress.phase == .waiting {
                        HStack(spacing: 6) {
                            if model.busy { ProgressView().controlSize(.mini) }
                            Text(progress.phase == .restoring ? "恢复原网络" : model.retryUntil == nil ? "等待网络恢复" : "将在 \(Int(ceil(max(0, (model.retryUntil ?? now) - now)))) 秒后重试")
                        }.font(.system(size: 11)).foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 8) {
                            ForEach(phases, id: \.0) { phase, title in
                                VStack(spacing: 4) {
                                    HStack(spacing: 3) {
                                        Image(systemName: progress.hasFinished(phase) || (phase == .applying && model.proxyRetainedDuringRecovery) ? "checkmark.circle.fill" : progress.phase == phase ? "circle.dotted" : "circle")
                                        Text(title)
                                    }.foregroundStyle(progress.hasFinished(phase) || progress.phase == phase ? accent : .secondary)
                                    Text(phase == .applying && model.proxyRetainedDuringRecovery ? "已保持" : progress.hasFinished(phase) || progress.phase == phase ? String(format: "%.1f s", progress.duration(of: phase, at: now)) : "—")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }.font(.system(size: 11)).frame(maxWidth: .infinity)
                            }
                        }
                    }
                    HStack(spacing: 16) {
                        Text("\(progress.kind == .disconnect ? "断开" : progress.kind == .switching ? "切换" : progress.kind == .reconnect ? "重连" : "总连接") \(String(format: "%.1f s", progress.elapsed(at: now)))")
                        if model.connected {
                            Text(model.latency.map { "HTTPS 响应 \($0) ms" } ?? "正在检查响应")
                                .help("通过当前隧道请求轻量 HTTPS 检测地址，包含建连与服务响应时间；每 30 秒更新。")
                        }
                    }.font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Text("连接后显示阶段耗时和网络响应").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }.frame(height: 72).padding(.horizontal, 24)
        }
    }
}

struct Dashboard: View {
    static let width: CGFloat = 360
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var model: AppModel
    @State private var showDetails = false
    private var mint: Color { Color(rgb: scheme == .dark ? 0x63F6C6 : 0x007D69) }
    private var violet: Color { Color(rgb: scheme == .dark ? 0xB9ADFF : 0x6856C8) }

    var body: some View {
        VStack(spacing: 0) {
            header.frame(height: 46)
            connection.padding(.vertical, 14)
            if model.connected { activity.padding(.top, 4).padding(.bottom, 8) }
            if let result = resultText, !model.storageError {
                Button { showDetails = true } label: {
                    HStack(spacing: 5) {
                        Text(result).lineLimit(1).truncationMode(.tail)
                        Image(systemName: "chevron.right").font(.system(size: 10))
                    }.frame(maxWidth: .infinity, minHeight: 26, alignment: .leading).contentShape(Rectangle())
                }.font(.system(size: 12)).foregroundStyle(notice == nil ? Color.secondary : scheme == .dark ? Color.orange : Color(rgb: 0x99420C))
                    .buttonStyle(.plain).help(result)
            }
            shortcuts.padding(.top, 14).padding(.bottom, 19)
        }
        .padding(.horizontal, 22).frame(width: Self.width)
        .background { SignalBackground() }
    }

    private var header: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: 5) {
                SignalMark().fill(mint).frame(width: 21, height: 15).accessibilityHidden(true)
                Text("去美国").font(.system(size: 14, weight: .semibold))
            }.frame(maxWidth: .infinity)
            WindowControls().frame(width: 58, height: 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { showDetails = true } label: {
                Image(systemName: "info.circle").font(.system(size: 16))
                    .foregroundStyle(.secondary).frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(InteractiveStyle(surface: .segment))
            .accessibilityLabel("连接详情").help("连接详情与出口验证")
            .popover(isPresented: $showDetails) { details }
        }
    }

    private var connection: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.statusTitle)
                    .font(.system(size: 27, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.76)
                statusLine.font(.system(size: 13)).foregroundStyle(.secondary)
                    .lineLimit(1).monospacedDigit()
            }
            Spacer(minLength: 0)
            primaryAction
        }
    }

    @ViewBuilder private var statusLine: some View {
        if model.busy, let progress = model.connectionProgress {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let now = ProcessInfo.processInfo.systemUptime
                if progress.phase == .waiting, let until = model.retryUntil {
                    Text("\(Int(ceil(max(0, until - now)))) 秒后重试")
                } else {
                    Text(phaseTitle(progress.phase) + "  " + String(Int(progress.elapsed(at: now))) + " 秒")
                }
            }
        } else if model.loadingProfiles || model.busy {
            Text("请稍候")
        } else if model.storageError {
            Text("在系统提示中允许钥匙串访问")
        } else if let profile = model.displayedProfile {
            HStack(spacing: 9) {
                Text(profile.name).truncationMode(.middle).help(profile.name)
                if model.connected, let start = model.connectedAt {
                    Circle().fill(Color.secondary.opacity(0.6)).frame(width: 3, height: 3)
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        Text(Self.duration(tick.date.timeIntervalSince(start)))
                            .font(.system(size: 13, design: .monospaced))
                    }.fixedSize()
                }
            }
        } else {
            Text("添加服务器或导入已有配置")
        }
    }

    private var primaryAction: some View {
        let waiting = model.busy || model.loadingProfiles
        let active = model.connected
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button { model.performPrimaryAction() } label: {
            HStack(spacing: 6) {
                if waiting {
                    ProgressView().controlSize(.small)
                    if model.busy && model.state != .disconnecting { Text("取消") }
                } else if model.storageError || model.profiles.isEmpty {
                    Text(model.storageError ? "解锁" : "添加")
                } else {
                    Image(systemName: "power")
                    Text(active ? "断开" : "连接")
                }
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(active || waiting ? mint : Color.white)
            .frame(width: 84, height: 38)
            .background(active || waiting ? mint.opacity(0.10) : Color(rgb: 0x00765E), in: shape)
            .background(.thinMaterial, in: shape)
            .overlay(shape.strokeBorder(active || waiting ? mint.opacity(0.32) : .white.opacity(0.18)))
            .contentShape(shape)
        }
        .fixedSize()
        .buttonStyle(InteractiveStyle(surface: .power))
        .disabled(model.loadingProfiles || model.state == .disconnecting)
        .accessibilityLabel(model.primaryActionTitle).help(model.primaryActionTitle)
    }

    private var activity: some View {
        let rates = model.traffic.rates
        return VStack(spacing: 14) {
            TrafficGraph(rates: rates, download: mint, upload: violet)
                .frame(height: 64).padding(.horizontal, -5)
            HStack(spacing: 6) {
                rate("下载", symbol: "arrow.down", color: mint, value: rates.last?.down)
                rate("上传", symbol: "arrow.up", color: violet, value: rates.last?.up)
                reading("响应", symbol: "waveform.path.ecg", color: .secondary,
                        number: model.latency.map { String($0) }, unit: "ms")
                    .frame(width: 78)
                    .help("通过当前隧道测量的 HTTPS 响应时间，包含建连与服务响应。")
            }
        }
    }

    private func rate(_ label: String, symbol: String, color: Color, value: Double?) -> some View {
        let amount = value ?? 0
        let unit = amount >= 1e9 ? "GB/s" : amount >= 1e6 ? "MB/s" : amount >= 1e3 ? "KB/s" : "B/s"
        let divisor = amount >= 1e9 ? 1e9 : amount >= 1e6 ? 1e6 : amount >= 1e3 ? 1e3 : 1
        let number = amount / divisor
        let text = value.map { _ in String(format: divisor == 1 || number >= 100 ? "%.0f" : "%.2f", number) }
        return reading(label, symbol: symbol, color: color, number: text, unit: unit)
    }

    private func reading(_ label: String, symbol: String, color: Color, number: String?, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 12, weight: .bold)).foregroundStyle(color)
                Text(label).foregroundStyle(.secondary).font(.system(size: 12, weight: .medium))
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(number ?? "—").font(.system(size: 21, weight: .semibold, design: .rounded)).monospacedDigit()
                if number != nil { Text(unit).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary) }
            }.lineLimit(1).minimumScaleFactor(0.74)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var resultText: String? {
        if model.isSpeedTesting {
            return model.speedBytes > 0 ? String(format: "正在下载 %.1f / 5 MB", Double(model.speedBytes) / 1e6) : model.speedStage
        }
        if let notice { return notice }
        var values: [String] = []
        if let download = model.speedReport?.download {
            values.append(download.ok ? String(format: "测速 %.1f Mbps", download.mbps) : "下载测速未完成")
        } else if !model.speedStage.isEmpty { values.append(model.speedStage) }
        return values.isEmpty ? nil : values.joined(separator: "    ")
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    private func phaseTitle(_ phase: ConnectionProgress.Phase) -> String {
        switch phase {
        case .server: return "连接服务器"
        case .checking: return "验证网络"
        case .applying: return "接入 Mac"
        case .restoring: return "恢复原网络"
        case .waiting: return "等待网络恢复"
        }
    }

    private var notice: String? {
        model.actionMessage ?? model.exitError ?? model.speedError ?? limitedResponse
    }

    private var limitedResponse: String? {
        guard let site = model.speedReport?.ordinary, site.limited else { return nil }
        return site.message.isEmpty ? "测速请求受限" : site.message
    }

    private var shortcuts: some View {
        HStack(spacing: 8) {
            Button { model.showCloudSetup = true } label: { shortcut("连接设置", "slider.horizontal.3") }
                .disabled(model.busy || model.loadingProfiles)
            Button { DirectDomainEditor.show() } label: { shortcut("直连域名", "list.bullet") }
                .disabled(model.busy)
            Button { model.isSpeedTesting ? model.stopSpeedTest() : model.startSpeedTest() } label: {
                shortcut(model.isCancellingSpeed ? "停止中" : model.isSpeedTesting ? "停止" : model.connected ? "测速" : "本机测速",
                         model.isSpeedTesting ? "stop.circle" : "speedometer")
            }
            .disabled(model.busy || model.isVerifyingExit || model.isCancellingSpeed || model.diagnosticRunning)
            .help("最多下载 5 MB，检测响应和下载速度。")
        }.buttonStyle(InteractiveStyle(surface: .power))
    }

    private func shortcut(_ label: String, _ symbol: String) -> some View {
        HStack(spacing: 5) { Image(systemName: symbol); Text(label) }
            .font(.system(size: 12, weight: .medium)).lineLimit(1)
            .foregroundStyle(scheme == .dark ? Color.white : Color(rgb: 0x1A3242))
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(.white.opacity(scheme == .dark ? 0.08 : 0.30), in: Capsule())
            .overlay(Capsule().strokeBorder(LinearGradient(colors: [.white.opacity(0.6), .white.opacity(0.1)],
                                                            startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8))
            .contentShape(Capsule()).signalGlass()
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("连接详情").font(.headline)
                Spacer()
                if model.connected {
                    Button(model.isVerifyingExit ? "验证中…" : model.exitVerification == nil ? "验证出口" : "重新验证") {
                        model.verifyExit()
                    }.disabled(model.isVerifyingExit || model.isSpeedTesting)
                }
            }
            if let name = model.displayedProfile?.name { Text(name).textSelection(.enabled) }
            if model.connected && model.packetTunnelActive { Text(model.protectionNote) }
            if let message = model.actionMessage { Text(message).fixedSize(horizontal: false, vertical: true) }
            if let message = model.exitError { Text(message) }
            if let message = model.speedError { Text(message) }
            if let message = limitedResponse { Text(message) }
            ConnectionFeedbackView()
            if let result = model.exitVerification {
                Divider()
                Text(result.region + "  " + result.ip).textSelection(.enabled)
                Text("出口验证于 " + result.verifiedAt.formatted(date: .omitted, time: .standard))
            }
            if let report = model.speedReport {
                Divider()
                if let date = ISO8601DateFormatter().date(from: report.checkedAt) {
                    Text("上次测速  " + date.formatted(date: .abbreviated, time: .standard))
                }
                if let site = report.ordinary {
                    Text((site.route == "tunnel" ? "代理" : "直连") + (site.ok ? "响应  \(site.responseMs) ms" : "") + "  " + (site.ok && !site.limited ? "\(site.samples ?? 1) 次采样" : site.message))
                    if let warm = site.warmMs, (site.warmSamples ?? 0) > 0 { Text("复用连接响应  \(warm) ms") }
                }
                if let download = report.download {
                    Text(download.ok ? String(format: "%.1f Mbps，下载 %.1f MB 用时 %.1f 秒，含建连", download.mbps, Double(download.bytes)/1e6, Double(download.durationMs)/1000) : download.message)
                }
            }
        }.font(.system(size: 12)).padding(18).frame(width: 340)
    }
}
