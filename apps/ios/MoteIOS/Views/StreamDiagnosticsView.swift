import SwiftUI

#if os(iOS)
struct StreamDiagnosticsView: View {
    @ObservedObject var session: MoteClientSession
    @Environment(\.dismiss) private var dismiss

    private func ms(_ value: UInt32?) -> String {
        value.map { "\($0) ms" } ?? "—"
    }

    private func routeName(_ route: UInt8) -> String {
        switch route {
        case 1: L10n.privateIPFull
        case 2: L10n.otherIPFull
        case 3: L10n.relayFull
        default: L10n.quicConnecting
        }
    }

    private var interfaceLabel: String {
        guard let path = session.systemNetwork else { return "—" }
        guard path.status == .satisfied else { return L10n.t("暂不可用", "Unavailable") }
        var interfaces = [String]()
        if path.wifi { interfaces.append("Wi-Fi") }
        if path.cellular { interfaces.append(L10n.t("蜂窝", "Cellular")) }
        if path.wired { interfaces.append(L10n.t("有线", "Ethernet")) }
        if path.other { interfaces.append(L10n.t("其他接口", "Other interface")) }
        return interfaces.isEmpty ? "—" : interfaces.joined(separator: " · ")
    }

    private var costLabel: String {
        guard let path = session.systemNetwork, path.status == .satisfied else { return "—" }
        var flags = [String]()
        if path.expensive { flags.append(L10n.t("高成本", "Expensive")) }
        if path.constrained { flags.append(L10n.t("低数据模式", "Low Data Mode")) }
        return flags.isEmpty ? L10n.t("无特殊标记", "No flags") : flags.joined(separator: " · ")
    }

    private func stageName(_ stage: VideoStageProgress.Stage) -> String {
        switch stage {
        case .capture: L10n.t("采集", "Capture")
        case .encode: L10n.t("编码", "Encode")
        case .write: L10n.t("传输写入", "Transport write")
        case .receive: L10n.t("手机接收", "Receive")
        case .decode: L10n.t("解码", "Decode")
        case .display: L10n.t("上屏", "Display")
        }
    }

    private func activityName(_ kind: VideoActivity.Kind) -> String {
        switch kind {
        case .legacy: L10n.t("基础策略", "Standard")
        case .reading: L10n.t("静止阅读", "Reading")
        case .scrolling: L10n.t("滚动中", "Scrolling")
        case .settling: L10n.t("停滚后恢复清晰度", "After scrolling")
        case .input: L10n.t("点按或输入", "Tap or edit")
        case .dynamic: L10n.t("一般画面", "Regular video")
        }
    }

    private func interactionName(_ kind: InteractionTimings.Kind) -> String {
        switch kind {
        case .open: L10n.t("打开窗口至首帧", "Open window to first frame")
        case .pane: L10n.t("切栏至首帧", "Switch pane to first frame")
        case .foreground: L10n.t("返回前台至首帧", "Resume to first frame")
        case .reconnect: L10n.t("确认断线至首帧", "Disconnect detected to first frame")
        case .probeWait: L10n.t("探测无回应至超时", "Probe silence to timeout")
        case .redial: L10n.t("首次重拨至连上", "First retry to connected")
        case .network: L10n.t("切换网络至首帧", "Network change to first frame")
        case .tapReceipt: L10n.t("点击至 Mac 派发回执", "Tap to Mac dispatch acknowledgement")
        case .visibleChange: L10n.t("点击至画面变化 · 估算", "Tap to visible change · est.")
        case .stall: L10n.t("操作后等待画面超过 500 ms", "Frame waits over 500 ms after input")
        }
    }

    private func summary(_ row: InteractionTimings.Row) -> String {
        if row.kind == .stall {
            return L10n.t("\(row.count) 次 · 累计 \(row.totalMs) ms", "Count \(row.count) · Total \(row.totalMs) ms")
        }
        var values = [L10n.t("\(row.count) 个样本", "Samples \(row.count)")]
        if let median = row.median {
            values.append(L10n.t("中位数 \(median) ms", "Median \(median) ms"))
        }
        if row.count >= 20, let p95 = row.p95 {
            values.append("P95 \(p95) ms")
        }
        if row.failures > 0 {
            values.append(L10n.t("失败 \(row.failures) 次", "Failures \(row.failures)"))
        }
        return values.joined(separator: " · ")
    }

    @State private var details = false

    private func reading(_ title: String, _ value: String, first: Bool = false) -> some View {
        VStack(spacing: 0) {
            if !first { MoteUI.line.frame(height: 0.5).padding(.leading, 16) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text(title).fontWeight(.semibold).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    Text(value).foregroundStyle(MoteUI.secondary).fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).fontWeight(.semibold)
                    Text(value).foregroundStyle(MoteUI.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 53)
            .accessibilityElement(children: .combine)
        }
    }

    private var overview: some View {
        VStack(spacing: 42) {
            MoteSettingsGroup(title: L10n.t("连接", "Connection")) {
                reading(L10n.t("已选路径", "Selected path"), session.shortPathLabel, first: true)
                reading(L10n.t("手机系统网络", "Phone network"), interfaceLabel)
                reading(L10n.t("应用往返时间", "App round trip"), ms(session.readings.control))
            }
            if let counts = session.videoCounts {
                let totals = session.mediaReport.totals
                MoteSettingsGroup(title: L10n.t("当前视频流", "Current video stream"),
                                  note: L10n.t("各项计数的起点不同，不能相减计算丢帧。\n窗口静止时，画面可能不会更新。",
                                               "Counters start at different times. Subtraction cannot measure frame loss. A still window may not update.")) {
                    reading(L10n.t("Mac 采集 / 编码", "Mac capture / encode"), "\(counts.captured) / \(counts.encoded)", first: true)
                    reading(L10n.t("写入 / 接收", "Write / receive"), "\(counts.written) / \(totals.received)")
                    reading(L10n.t("解码 / 上屏", "Decode / display"), "\(totals.decoded) / \(totals.displayed)")
                    if let stage = session.waitingStage {
                        reading(L10n.t("等待更新", "Waiting for progress"), stageName(stage))
                    }
                }
            }
        }
    }

    private var linkMetrics: some View {
        MoteSettingsGroup(title: L10n.t("传输详情", "Transport"),
                          note: L10n.t("IP 直连也可能经过虚拟网络。应用往返来自控制探测，与点击回执和画面变化分别计时。",
                                       "Direct IP may use a virtual network. App probes, tap acknowledgements and visible changes have separate timings.")) {
            reading(L10n.t("网络成本", "Network cost"), costLabel, first: true)
            reading(L10n.t("手机路径", "Phone path"), session.fullPathLabel)
            reading(L10n.t("Mac 路径", "Mac path"), routeName(session.readings.host.kind))
            reading("iPhone QUIC RTT", ms(session.readings.phone.rtt))
            reading("Mac QUIC RTT", ms(session.readings.host.rtt))
            reading(L10n.t("目标码率", "Target bitrate"), session.targetKbps == 0
                    ? "—" : String(format: "%.1f Mbps", Double(session.targetKbps) / 1000))
        }
    }

    @ViewBuilder
    private var pathMetrics: some View {
        if let transport = session.transport {
            MoteSettingsGroup(title: L10n.t("中继与收发", "Relay and packets"),
                              note: L10n.t("中继在线时仍可直连。数据报含网络探测，不能仅凭数量判断画面是否更新。",
                                           "An online relay can coexist with direct IP. Datagrams include probes and do not establish video progress.")) {
                reading(L10n.t("手机中继", "Phone relay"), transport.relayOnline
                        ? L10n.t("在线", "Online") : L10n.t("未就绪", "Not ready"), first: true)
                reading(L10n.t("所选路径发出 / 收到", "Selected path sent / received"),
                        session.connectionPathKind == 0 ? "—" : "\(transport.sent) / \(transport.received)")
            }
            if let quality = transport.quality {
                MoteSettingsGroup(title: L10n.t("路径质量评估", "Path quality"),
                                  note: L10n.t("候选路径仅供对照，不参与实际选路。闲置时可能没有吞吐量样本。",
                                               "Suggestions do not change the route. Throughput can be unavailable while idle.")) {
                    reading(L10n.t("样本距今", "Sample age"), ms(quality.sampleAgeMs), first: true)
                    reading(L10n.t("往返抖动", "RTT jitter"), ms(quality.jitterMs))
                    reading(L10n.t("新增丢包 / 拥塞事件", "New losses / congestion events"),
                            "\(quality.lostDelta) / \(quality.congestionDelta)")
                    reading(L10n.t("吞吐量", "Throughput"), quality.throughputKbps.map { "\($0) kbps" } ?? "—")
                    reading(L10n.t("候选路径", "Suggested path"),
                            (1...3).contains(quality.suggestedKind) ? routeName(quality.suggestedKind) : "—")
                }
            }
        }
    }

    private var adaptiveSection: some View {
        MoteSettingsGroup(title: L10n.t("交互自适应", "Adaptive video"),
                          note: L10n.t("积压比较 Mac 最新编码帧与已上屏帧的采集时间。未发现积压显示横线。关闭后使用基础策略。",
                                       "Backlog compares capture times of the latest Mac encode and the displayed frame. A dash means no known backlog. Turn off to use the standard policy.")) {
            Toggle(L10n.t("按操作调整画面传输", "Adapt video to interaction"), isOn: $session.adaptiveVideo)
                .tint(MoteUI.teal)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .frame(minHeight: 53)
            reading(L10n.t("当前反馈", "Current hint"), activityName(session.videoHints.activity))
            if session.videoHints.activity != .legacy {
                reading(L10n.t("已知画面积压", "Known frame backlog"),
                        ms(session.videoHints.videoLagMs > 0 ? session.videoHints.videoLagMs : nil))
            }
        }
    }

    @ViewBuilder
    private var mediaMetrics: some View {
        let report = session.mediaReport
        MoteSettingsGroup(title: L10n.t("延迟", "Latency"),
                          note: L10n.t("前两项是中位数。跨设备时间由往返探测估算，P95 取最近最多 120 帧。点击计时截至 Mac 派发点击后采集并上屏的首帧，内容可能尚未变化。",
                                       "The first two values are medians. Round trips estimate cross-device time. P95 uses up to 120 frames. Tap timing ends at the first displayed capture after dispatch. Its content may be unchanged.")) {
            reading(L10n.t("接收到上屏", "Receive to display"), ms(report.localMs), first: true)
            reading(L10n.t("采集到上屏 · 估算", "Capture to display · est."), ms(report.renderMs))
            reading(L10n.t("采集到上屏 · P95", "Capture to display · P95"), ms(report.renderP95Ms))
            reading(L10n.t("上次点击到后续首帧", "Last tap to next frame"), ms(report.tapMs))
        }
        MoteSettingsGroup(title: L10n.t("视频", "Video"),
                          note: L10n.t("采集与编码按视频流统计，写入和跳过按连接统计，接收、解码和上屏在路径变化或回到前台后重新统计。帧号缺口包括被跳过和替代的帧。前一环节继续而下一环节超过 1 秒无变化时，标记等待更新。",
                                       "Capture and encode counts belong to this stream. Writes and skips belong to the connection. Receive, decode and display counts reset after route changes or resume. ID gaps include skipped and replaced frames. A stage is flagged after one second without progress while the preceding stage advances.")) {
            reading(L10n.t("解码 / 上屏", "Decode / display"),
                    String(format: "%.0f / %.0f fps", report.decodedFPS, report.displayedFPS), first: true)
            reading(L10n.t("手机请求上限", "Requested limit"), "\(session.playbackLimit) fps")
            reading(L10n.t("接收帧号缺口", "Missing frame IDs"), String(report.missingTotal))
            reading(L10n.t("解码丢帧", "Decoder drops"), String(report.decoderTotal))
            if let counts = session.videoCounts {
                reading(L10n.t("本次连接跳过", "Skipped on this connection"), String(counts.skipped))
            }
        }
    }

    private var interactionSections: some View {
        let groups = Dictionary(grouping: session.performance.rows, by: \.route)
        let routes = groups.keys.sorted()
        let note = L10n.t("每项保留最近最多 120 次样本，满 20 次显示 P95。失败次数按会话累计。点击后的画面变化按亮度估算，动画也可能触发。未检测到变化的点击不计入这项估算。",
                          "Each metric covers up to 120 samples. P95 appears after 20. Failures are session totals. Brightness changes may include animations. Taps with no visible change are excluded from this estimate.")
        return ForEach(routes, id: \.self) { route in
            let rows = groups[route] ?? []
            MoteSettingsGroup(title: L10n.t("交互耗时 · \(routeName(route))", "Interaction times · \(routeName(route))"),
                              note: route == routes.last ? note : "") {
                ForEach(rows) { row in
                    reading(interactionName(row.kind), summary(row), first: row.id == rows.first?.id)
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            MoteSettingsBar(title: L10n.t("性能诊断", "Stream diagnostics")) { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    overview
                    DisclosureGroup(isExpanded: $details) {
                        VStack(spacing: 26) {
                            linkMetrics
                            pathMetrics
                            mediaMetrics
                            interactionSections
                        }
                        .padding(.top, 20)
                    } label: {
                        Text(L10n.t("详细诊断", "Detailed diagnostics"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(MoteUI.blue)
                            .frame(minHeight: 44)
                    }
                    .tint(MoteUI.blue)
                    adaptiveSection
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 32)
            }
            .monospacedDigit()
        }
        .foregroundStyle(MoteUI.ink)
        .background(MoteUI.background.ignoresSafeArea())
    }
}
#endif
