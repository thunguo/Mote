import AVFoundation
import SwiftUI

#if os(iOS)
public struct PairingView: View {
    @ObservedObject var session: MoteClientSession
    @State private var route: Route?
    private enum Route: String, Identifiable {
        case scan, manual, network
        var id: String { rawValue }
    }

    public init(session: MoteClientSession) {
        self.session = session
    }

    private var connecting: Bool {
        switch session.connectionState {
        case .connecting, .reconnecting: true
        default: false
        }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                HStack(spacing: 10) {
                    Image("MoteLogo").resizable().frame(width: 42, height: 42)
                        .accessibilityHidden(true)
                    Text("Mote").font(.title2.bold())
                    Spacer()
                    Button {
                        route = .network
                    } label: {
                        Image(systemName: "network")
                            .font(.body.weight(.medium))
                            .foregroundStyle(MoteUI.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(L10n.networkAndRelay)
                    .disabled(connecting)
                }
                if !session.savedHosts.isEmpty || connecting {
                    status
                    savedHosts
                }
                if session.savedHosts.isEmpty {
                    PairingIllustration()
                        .frame(maxWidth: 430)
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 18) {
                        Text(L10n.t("连接你的 Mac", "Connect your Mac"))
                            .font(.title.bold())
                            .accessibilityAddTraits(.isHeader)
                        Text(L10n.t("在 Mac 菜单栏打开 Mote，选择「配对设备」。\n在这里扫描 Mac 上显示的二维码。",
                                    "Open Mote in the Mac menu bar and choose Pair Device. Scan the code shown on your Mac here."))
                            .font(.callout).lineSpacing(7)
                            .foregroundStyle(MoteUI.secondary)
                    }
                    .padding(.horizontal, 5)
                    if !connecting { status }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 12) {
                Button {
                    MoteHaptics.tap()
                    route = .scan
                } label: {
                    Text(L10n.t("扫描配对码", "Scan pairing code"))
                        .font(.callout.bold())
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 57)
                        .background(MoteUI.navy, in: RoundedRectangle(cornerRadius: 17))
                }
                Button { route = .manual } label: {
                    Text(L10n.t("手动粘贴配对信息", "Paste pairing details manually"))
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 17))
                }
                Text(L10n.t("请只连接你信任的 Mac", "Only connect to a Mac you trust"))
                    .font(.caption).foregroundStyle(MoteUI.secondary)
                    .padding(.top, 3)
            }
            .buttonStyle(MoteTactileButtonStyle())
            .disabled(connecting)
            .opacity(connecting ? 0.55 : 1)
            .padding(.horizontal, 20)
            .padding(.top, 12).padding(.bottom, 18)
            .background(MoteUI.background)
        }
        .foregroundStyle(MoteUI.ink)
        .background(MoteUI.background.ignoresSafeArea())
        .fullScreenCover(item: $route) { destination in
            switch destination {
            case .scan, .manual:
                PairingEntry(manual: destination == .manual) { ticket in
                    guard route != nil, !connecting else { return }
                    MoteHaptics.tap()
                    route = nil
                    session.pairAndConnect(ticketJSON: ticket)
                }
            case .network:
                ConnectionSettingsSheet(session: session)
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch session.connectionState {
        case let .connecting(name), let .reconnecting(name):
            HStack(spacing: 12) {
                ProgressView()
                Text(L10n.connectingTo(MoteClientSession.prettyHostName(name)))
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                Button(L10n.cancel) { session.disconnect() }
                    .foregroundStyle(MoteUI.blue)
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 18))
        case let .error(message):
            Label(message, systemImage: "exclamationmark.circle")
                .font(.subheadline).foregroundStyle(MoteUI.warning)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(MoteUI.warningSurface, in: RoundedRectangle(cornerRadius: 18))
        default: EmptyView()
        }
    }

    @ViewBuilder
    private var savedHosts: some View {
        if !session.savedHosts.isEmpty {
            MoteSettingsGroup(title: L10n.yourMacs) {
                ForEach(session.savedHosts) { host in
                    if host.id != session.savedHosts.first?.id {
                        MoteUI.line.frame(height: 0.5).padding(.leading, 64)
                    }
                    Button {
                        MoteHaptics.tap()
                        session.connectSavedHost(host)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "desktopcomputer")
                                .font(.title2)
                                .foregroundStyle(MoteUI.blue)
                                .frame(width: 34)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(MoteClientSession.prettyHostName(host.hostName))
                                    .font(.callout.weight(.semibold))
                                    .lineLimit(2)
                                Text(Date(timeIntervalSince1970: host.lastConnectedUnix), style: .relative)
                                    .font(.footnote).foregroundStyle(MoteUI.secondary)
                            }
                            Spacer(minLength: 4)
                            Text(L10n.connect).font(.subheadline.bold()).foregroundStyle(MoteUI.blue)
                        }
                        .multilineTextAlignment(.leading)
                        .padding(16)
                        .contentShape(Rectangle())
                    }
                    .contextMenu {
                        Button(role: .destructive) { session.removeSavedHost(host) } label: {
                            Label(L10n.t("移除此 Mac", "Remove Mac"), systemImage: "trash")
                        }
                    }
                    .buttonStyle(MoteTactileButtonStyle())
                }
            }
            .disabled(connecting)
        }
    }
}

/// Native vector art. The Mac display contains a landscape, never a previous frame.
private struct PairingIllustration: View {
    var body: some View {
        GeometryReader { proxy in
            let unit = proxy.size.width / 362
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [MoteUI.blueSoft, MoteUI.mint.opacity(0.65)],
                               startPoint: .top, endPoint: .bottom)
                RoundedRectangle(cornerRadius: 3 * unit)
                    .fill(Color(red: 0.65, green: 0.71, blue: 0.81))
                    .frame(width: 40 * unit, height: 17 * unit)
                    .offset(x: 151 * unit, y: 172 * unit)
                Capsule().fill(Color(red: 0.53, green: 0.61, blue: 0.73))
                    .frame(width: 88 * unit, height: 5 * unit)
                    .offset(x: 127 * unit, y: 188 * unit)
                coastline
                    .frame(width: 197 * unit, height: 125 * unit)
                    .clipShape(RoundedRectangle(cornerRadius: 9 * unit))
                    .padding(6 * unit)
                    .background(MoteUI.navy, in: RoundedRectangle(cornerRadius: 13 * unit))
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 4)
                    .offset(x: 66 * unit, y: 36 * unit)
                Image(systemName: "viewfinder")
                    .font(.system(size: 21 * unit, weight: .semibold))
                    .foregroundStyle(Color(red: 0.03, green: 0.43, blue: 0.39))
                    .overlay(Capsule().fill(Color(red: 0.03, green: 0.43, blue: 0.39))
                        .frame(width: 15 * unit, height: 2 * unit))
                    .frame(width: 46 * unit, height: 46 * unit)
                    .background(Color(red: 0.86, green: 0.96, blue: 0.94), in: Circle())
                    .frame(width: 66 * unit, height: 135 * unit)
                    .background(.white, in: RoundedRectangle(cornerRadius: 13 * unit))
                    .padding(4 * unit)
                    .background(MoteUI.navy, in: RoundedRectangle(cornerRadius: 17 * unit))
                    .shadow(color: .black.opacity(0.18), radius: 3, y: 3)
                    .offset(x: 232 * unit, y: 65 * unit)
            }
            .clipShape(RoundedRectangle(cornerRadius: 26 * unit))
        }
        .aspectRatio(362.0 / 229, contentMode: .fit)
    }

    private var coastline: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 197, y: size.height / 125)
            func shape(_ points: [CGPoint]) -> Path {
                var path = Path()
                path.addLines(points)
                path.closeSubpath()
                return path
            }
            func island(_ color: Color, _ points: [(Int, Int)]) {
                let outline = shape(points.map { CGPoint(x: $0.0, y: $0.1) })
                context.fill(outline, with: .color(color))
            }
            func wash(_ top: Int, _ bottom: Int, _ first: Color, _ last: Color) {
                let rect = CGRect(x: 0, y: top, width: 197, height: bottom - top)
                context.fill(Path(rect), with: .linearGradient(Gradient(colors: [first, last]),
                             startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: bottom)))
            }
            wash(0, 68, Color(red: 0.5, green: 0.78, blue: 0.93), Color(red: 0.79, green: 0.87, blue: 0.85))
            context.fill(Path(ellipseIn: CGRect(x: 133, y: 26, width: 23, height: 23)),
                         with: .color(Color(red: 1, green: 0.96, blue: 0.81)))
            island(Color(red: 0.46, green: 0.62, blue: 0.75),
                   [(0,54),(28,60),(46,50),(60,55),(82,45),(107,58),(124,61),(147,53),(188,57),(197,69),(0,69)])
            wash(67, 125, Color(red: 0.28, green: 0.74, blue: 0.72), Color(red: 0.05, green: 0.48, blue: 0.55))
            island(Color(red: 0.15, green: 0.35, blue: 0.49),
                   [(0,36),(16,41),(31,57),(46,61),(52,70),(84,78),(0,80)])
            island(Color(red: 0.86, green: 0.97, blue: 0.96), [(0,80),(79,78),(43,82),(37,85),(26,85),(0,96)])
            island(Color(red: 0.14, green: 0.58, blue: 0.51), [(0,89),(30,102),(46,102),(71,118),(0,125)])
            island(Color(red: 0.09, green: 0.29, blue: 0.39), [(0,99),(23,108),(42,107),(58,111),(83,125),(0,125)])
            island(Color(red: 0.06, green: 0.24, blue: 0.33), [(197,66),(156,105),(142,111),(114,125),(197,125)])
            island(.white, [(139,54),(139,90),(127,90)])
            island(.orange, [(141,62),(148,90),(141,90)])
            island(Color(red: 0.06, green: 0.22, blue: 0.34), [(127,92),(149,92),(145,96),(131,96)])
            for (x, y, width) in [(113,77,8),(36,88,4),(72,94,12),(107,85,14),(122,99,18),(90,111,23),(54,97,6)] {
                context.fill(Path(CGRect(x: x, y: y, width: width, height: 1)), with: .color(.white.opacity(0.72)))
            }
        }
    }
}

private struct PairingEntry: View {
    @State var manual: Bool
    let onTicket: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var ticket = ""
    @State private var torch = false
    @State private var cameraDenied = false
    @State private var cameraUnavailable = false

    private var mint: Color { Color(red: 0.39, green: 0.9, blue: 0.82) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.backward")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L10n.t("返回", "Back"))
                Text(manual ? L10n.t("手动配对", "Manual pairing") : L10n.t("扫描配对码", "Scan pairing code"))
                    .font(.headline.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if !manual {
                    Button(L10n.t("粘贴配对码", "Paste code")) {
                        torch = false
                        manual = true
                    }
                    .font(.subheadline.bold()).foregroundStyle(mint)
                    .frame(minHeight: 44)
                }
            }
            .padding(.leading, 7)
            .padding(.trailing, 20)
            ScrollView {
                if manual { manualEntry } else { scanner }
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .foregroundStyle(manual ? MoteUI.ink : Color.white)
        .background((manual ? MoteUI.background : MoteUI.terminal).ignoresSafeArea())
        .preferredColorScheme(manual ? nil : .dark)
    }

    private var manualEntry: some View {
        VStack(alignment: .leading, spacing: 26) {
            Text(L10n.t("粘贴配对信息", "Paste pairing details"))
                .font(.title2.bold())
            Text(L10n.t("复制 Mac 菜单栏中显示的完整配对信息。",
                        "Copy the complete pairing details from Mote in your Mac menu bar."))
                .font(.subheadline).foregroundStyle(MoteUI.secondary)
            TextEditor(text: $ticket)
                .scrollContentBackground(.hidden)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.subheadline, design: .monospaced))
                .padding(13)
                .frame(minHeight: 162)
                .background(MoteUI.surface, in: RoundedRectangle(cornerRadius: 20))
                .overlay(alignment: .topLeading) {
                    if ticket.isEmpty {
                        Text(L10n.t("配对信息", "Pairing details"))
                            .font(.subheadline).foregroundStyle(MoteUI.secondary)
                            .padding(18).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .accessibilityLabel(L10n.t("配对信息", "Pairing details"))
                .privacySensitive()
            Button {
                let input = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !input.isEmpty else { return }
                ticket = ""
                onTicket(input)
            } label: {
                Text(L10n.connect)
                    .font(.callout.bold()).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(MoteUI.navy, in: RoundedRectangle(cornerRadius: 17))
            }
            .buttonStyle(MoteTactileButtonStyle())
            .disabled(ticket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.top, 60)
    }

    @ViewBuilder
    private var scanner: some View {
        if cameraDenied || cameraUnavailable {
            ContentUnavailableView {
                Label(cameraDenied ? L10n.cameraDeniedTitle : L10n.t("相机不可用", "Camera unavailable"),
                      systemImage: "camera.fill")
            } description: {
                Text(cameraDenied ? L10n.cameraDeniedDesc : L10n.t("请粘贴 Mac 上的配对信息。", "Paste your Mac pairing details."))
            } actions: {
                if cameraDenied {
                    Button(L10n.openSettings) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    .tint(mint)
                }
            }
            .padding(.top, 84)
        } else {
            VStack(spacing: 54) {
                Text(L10n.t("将 Mac 上的配对码放入取景框", "Fit your Mac pairing code inside the frame"))
                    .font(.headline.bold()).multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                QRScannerCameraView(torchEnabled: torch, onPermissionDenied: { cameraDenied = true },
                                    onUnavailable: { cameraUnavailable = true }) { raw in
                    if !manual { onTicket(raw) }
                }
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 310)
                .clipShape(RoundedRectangle(cornerRadius: 22))
                .overlay {
                    ScanCorners()
                        .stroke(mint, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                        .padding(12)
                        .allowsHitTesting(false)
                }
                .padding(.horizontal, 28)
                VStack(spacing: 24) {
                    Text(L10n.t("配对时请保持两台设备在线", "Keep both devices online during pairing"))
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.80))
                    if AVCaptureDevice.default(for: .video)?.hasTorch == true {
                        Button { torch.toggle() } label: {
                            Image(systemName: torch ? "flashlight.on.fill" : "flashlight.off.fill")
                                .foregroundStyle(torch ? mint : Color.white)
                                .frame(width: 44, height: 44)
                                .background(MoteUI.command, in: Circle())
                        }
                        .accessibilityLabel(L10n.t("手电筒", "Flashlight"))
                        .accessibilityValue(torch ? L10n.t("开", "On") : L10n.t("关", "Off"))
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 66)
            .padding(.bottom, 16)
        }
    }
}

private struct ScanCorners: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let arm = rect.width * 0.13
        for x: CGFloat in [rect.minX, rect.maxX] {
            for y: CGFloat in [rect.minY, rect.maxY] {
                path.move(to: CGPoint(x: x + (x == rect.minX ? arm : -arm), y: y))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x, y: y + (y == rect.minY ? arm : -arm)))
            }
        }
        return path
    }
}

private struct QRScannerCameraView: UIViewControllerRepresentable {
    let torchEnabled: Bool
    let onPermissionDenied: () -> Void
    let onUnavailable: () -> Void
    let onScanned: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerVC {
        ScannerVC(onPermissionDenied: onPermissionDenied, onUnavailable: onUnavailable, onScanned: onScanned)
    }

    func updateUIViewController(_ uiViewController: ScannerVC, context: Context) {
        uiViewController.setTorch(torchEnabled)
    }

    static func dismantleUIViewController(_ controller: ScannerVC, coordinator: ()) {
        controller.stop()
    }

    final class ScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        private let onPermissionDenied: () -> Void
        private let onUnavailable: () -> Void
        private let onScanned: (String) -> Void
        private let captureSession = AVCaptureSession()
        private let cameraQueue = DispatchQueue(label: "app.mote.pairing.camera")
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var stopped = false

        init(onPermissionDenied: @escaping () -> Void, onUnavailable: @escaping () -> Void,
             onScanned: @escaping (String) -> Void) {
            self.onPermissionDenied = onPermissionDenied
            self.onUnavailable = onUnavailable
            self.onScanned = onScanned
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black

            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                setupCamera()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    DispatchQueue.main.async {
                        guard self?.stopped == false else { return }
                        if granted { self?.setupCamera() }
                        else { self?.onPermissionDenied() }
                    }
                }
            default:
                DispatchQueue.main.async { [weak self] in
                    self?.onPermissionDenied()
                }
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        func setTorch(_ on: Bool) {
            guard previewLayer != nil,
                  let dev = AVCaptureDevice.default(for: .video), dev.hasTorch,
                  dev.torchMode != (on ? .on : .off),
                  (try? dev.lockForConfiguration()) != nil else { return }
            dev.torchMode = on ? .on : .off
            dev.unlockForConfiguration()
        }

        private func setupCamera() {
            guard !stopped, previewLayer == nil else { return }
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  captureSession.canAddInput(input) else {
                DispatchQueue.main.async { [weak self] in self?.onUnavailable() }
                return
            }
            captureSession.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard captureSession.canAddOutput(output) else {
                DispatchQueue.main.async { [weak self] in self?.onUnavailable() }
                return
            }
            captureSession.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let preview = AVCaptureVideoPreviewLayer(session: captureSession)
            preview.frame = view.bounds
            preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
            self.previewLayer = preview
            cameraQueue.async { [captureSession] in captureSession.startRunning() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            stop()
        }

        func stop() {
            guard !stopped else { return }
            stopped = true
            setTorch(false)
            cameraQueue.async { [captureSession] in captureSession.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !stopped, let previewLayer else { return }
            for case let obj as AVMetadataMachineReadableCodeObject in metadataObjects {
                guard let bounds = previewLayer.transformedMetadataObject(for: obj)?.bounds,
                      previewLayer.bounds.contains(CGPoint(x: bounds.midX, y: bounds.midY)),
                      let str = obj.stringValue else { continue }
                stop()
                onScanned(str)
                break
            }
        }
    }
}
#endif
