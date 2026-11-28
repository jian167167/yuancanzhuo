import UIKit
import AVFoundation

final class VideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var videoLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    /// 直接把原始触摸事件转成 scrcpy 的 down/move/up，
    /// 这样点按、长按、拖动、两指缩放都跟手，而不会被手势识别器“吃掉”
    var onTouch: ((Int, CGPoint, CGSize, Int) -> Void)?

    private var ids: [UITouch: Int] = [:]
    private var nextId = 1

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        send(touches, phase: 0)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        send(touches, phase: 2)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        send(touches, phase: 1)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        send(touches, phase: 1)
    }

    private func send(_ touches: Set<UITouch>, phase: Int) {
        for t in touches {
            var pid = ids[t]
            if pid == nil, phase == 0 {
                // 最多两指，id 复用 1/2
                pid = ids.values.contains(1) ? 2 : 1
                ids[t] = pid
            }
            guard let id = pid else { continue }
            onTouch?(phase, t.location(in: self), bounds.size, id)
            if phase == 1 { ids.removeValue(forKey: t) }
        }
    }
}

final class PaddingLabel: UILabel {
    var padding = UIEdgeInsets(top: 7, left: 14, bottom: 7, right: 14)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: padding))
    }

    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + padding.left + padding.right, height: s.height + padding.top + padding.bottom)
    }
}

final class VideoContainer: UIView {
    let videoView = VideoView()
    var aspect: CGFloat = 1080.0 / 2400.0 {
        didSet { setNeedsLayout() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        addSubview(videoView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = bounds
        guard b.width > 0, b.height > 0 else { return }
        var w = b.width
        var h = w / aspect
        if h > b.height {
            h = b.height
            w = h * aspect
        }
        videoView.frame = CGRect(
            x: (b.width - w) / 2,
            y: (b.height - h) / 2,
            width: w,
            height: h
        )
    }
}

final class ViewController: UIViewController {

    private let client = StreamClient()
    private let container = VideoContainer()

    // 右侧竖排控制栏
    private let rootStack = UIStackView()
    private let sideBar = UIView()
    private let sideStack = UIStackView()
    private let statusDot = UIView()

    // 连接设置浮层
    private let settingsOverlay = UIView()
    private let backdrop = UIView()
    private let settingsCard = UIStackView()
    private let hostField = UITextField()
    private let portField = UITextField()
    private let tokenField = UITextField()
    private let deviceButton = UIButton(type: .system)
    private let qualitySeg = UISegmentedControl(items: ["流畅", "标准", "高清"])
    private let connectButton = UIButton(type: .system)

    private let exitFullscreenButton = UIButton(type: .system)
    private let toastLabel = PaddingLabel()
    private var toastWork: DispatchWorkItem?

    private var selectedSerial: String?
    private var connected = false
    private var isFullscreen = false
    private var wantConnected = false

    private let qualityValues = ["low", "mid", "high"]

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        buildUI()
        client.attach(to: container.videoView.videoLayer)

        client.onStatus = { [weak self] text in
            guard let self = self else { return }
            if text.hasPrefix("已连接") || text.hasPrefix("就绪") || text.hasPrefix("画面切换中") {
                self.connected = true
                self.wantConnected = true
                self.statusDot.backgroundColor = UIColor(red: 0.2, green: 0.85, blue: 0.4, alpha: 1)
                self.updateConnectButton()
                if !text.hasPrefix("画面切换中") { self.setSettings(visible: false) }
            } else if text.hasPrefix("断开") || text.hasPrefix("错误") || text.hasPrefix("连接失败") {
                self.connected = false
                self.statusDot.backgroundColor = UIColor(white: 0.45, alpha: 1)
                self.updateConnectButton()
                self.toast(text)
            }
        }

        client.onClosed = { [weak self] in
            guard let self = self, self.wantConnected, self.connected else { return }
            self.connected = false
            self.statusDot.backgroundColor = UIColor(white: 0.45, alpha: 1)
            self.updateConnectButton()
            self.toast("连接中断，正在重连…")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self = self, self.wantConnected else { return }
                self.client.reconnect()
            }
        }

        client.onVideoSize = { [weak self] size in
            guard let self = self, size.width > 0, size.height > 0 else { return }
            self.container.aspect = size.width / size.height
        }

        let d = UserDefaults.standard
        hostField.text = d.string(forKey: "host") ?? ""
        portField.text = d.string(forKey: "port") ?? "8080"
        tokenField.text = d.string(forKey: "token") ?? ""
        let qi = d.integer(forKey: "qualityIndex")
        qualitySeg.selectedSegmentIndex = (0...2).contains(qi) ? qi : 1

        reloadDevices()
    }

    override var prefersStatusBarHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { [.bottom] }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 投屏时别让 iPhone 自己锁屏
        UIApplication.shared.isIdleTimerDisabled = true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: - UI

    private func buildUI() {
        rootStack.axis = .horizontal
        rootStack.spacing = 0
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: view.topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        container.translatesAutoresizingMaskIntoConstraints = false
        container.setContentHuggingPriority(.defaultLow, for: .horizontal)
        container.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        buildSideBar()

        rootStack.addArrangedSubview(container)
        rootStack.addArrangedSubview(sideBar)

        buildExitFullscreen()
        buildToast()

        container.videoView.isUserInteractionEnabled = true
        container.videoView.isMultipleTouchEnabled = true
        container.videoView.onTouch = { [weak self] phase, point, size, pid in
            self?.client.sendTouch(phase: phase, point: point, in: size, pointerId: pid)
        }

        buildSettingsOverlay()
    }

    private func buildSideBar() {
        sideBar.backgroundColor = UIColor(white: 0.07, alpha: 1)
        sideBar.translatesAutoresizingMaskIntoConstraints = false
        sideBar.widthAnchor.constraint(equalToConstant: 56).isActive = true

        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.backgroundColor = UIColor(white: 0.45, alpha: 1)
        statusDot.layer.cornerRadius = 4
        statusDot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        statusDot.heightAnchor.constraint(equalToConstant: 8).isActive = true

        let dotHolder = UIView()
        dotHolder.translatesAutoresizingMaskIntoConstraints = false
        dotHolder.addSubview(statusDot)
        NSLayoutConstraint.activate([
            dotHolder.heightAnchor.constraint(equalToConstant: 22),
            statusDot.centerXAnchor.constraint(equalTo: dotHolder.centerXAnchor),
            statusDot.centerYAnchor.constraint(equalTo: dotHolder.centerYAnchor),
        ])

        sideStack.axis = .vertical
        sideStack.spacing = 6
        sideStack.alignment = .center
        sideStack.translatesAutoresizingMaskIntoConstraints = false
        sideStack.addArrangedSubview(dotHolder)
        sideStack.addArrangedSubview(makeSideButton("power", #selector(doPower)))
        sideStack.addArrangedSubview(makeSideButton("speaker.plus", #selector(doVolUp)))
        sideStack.addArrangedSubview(makeSideButton("speaker.minus", #selector(doVolDown)))
        sideStack.addArrangedSubview(separator())
        sideStack.addArrangedSubview(makeSideButton("arrowtriangle.left.fill", #selector(doBack)))
        sideStack.addArrangedSubview(makeSideButton("circle", #selector(doHome)))
        sideStack.addArrangedSubview(makeSideButton("square", #selector(doRecents)))
        sideStack.addArrangedSubview(separator())
        sideStack.addArrangedSubview(makeSideButton("keyboard", #selector(openKeyboard)))
        sideStack.addArrangedSubview(makeSideButton("camera", #selector(doShot)))
        sideStack.addArrangedSubview(separator())
        sideStack.addArrangedSubview(makeSideButton("arrow.up.left.and.arrow.down.right", #selector(toggleFullscreen)))
        sideStack.addArrangedSubview(makeSideButton("gearshape.fill", #selector(openSettings)))

        sideBar.addSubview(sideStack)
        NSLayoutConstraint.activate([
            sideStack.topAnchor.constraint(equalTo: sideBar.safeAreaLayoutGuide.topAnchor, constant: 12),
            sideStack.centerXAnchor.constraint(equalTo: sideBar.centerXAnchor),
            sideStack.bottomAnchor.constraint(lessThanOrEqualTo: sideBar.safeAreaLayoutGuide.bottomAnchor, constant: -6),
        ])
    }

    private func makeSideButton(_ symbol: String, _ action: Selector) -> UIButton {
        let b = UIButton(type: .system)
        let cfg = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        b.setImage(UIImage(systemName: symbol, withConfiguration: cfg), for: .normal)
        b.tintColor = .white
        b.backgroundColor = UIColor(white: 0.18, alpha: 1)
        b.layer.cornerRadius = 10
        b.addTarget(self, action: action, for: .touchUpInside)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 42).isActive = true
        b.heightAnchor.constraint(equalToConstant: 42).isActive = true
        return b
    }

    private func separator() -> UIView {
        let v = UIView()
        v.backgroundColor = UIColor(white: 0.3, alpha: 0.6)
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 24).isActive = true
        v.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return v
    }

    private func buildExitFullscreen() {
        exitFullscreenButton.setTitle("退出全屏", for: .normal)
        exitFullscreenButton.setTitleColor(.white, for: .normal)
        exitFullscreenButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        exitFullscreenButton.backgroundColor = UIColor(white: 0, alpha: 0.45)
        exitFullscreenButton.layer.cornerRadius = 15
        exitFullscreenButton.contentEdgeInsets = UIEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
        exitFullscreenButton.isHidden = true
        exitFullscreenButton.addTarget(self, action: #selector(toggleFullscreen), for: .touchUpInside)
        exitFullscreenButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(exitFullscreenButton)
        NSLayoutConstraint.activate([
            exitFullscreenButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            exitFullscreenButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            exitFullscreenButton.heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    private func buildToast() {
        toastLabel.textColor = .white
        toastLabel.font = .systemFont(ofSize: 13, weight: .medium)
        toastLabel.textAlignment = .center
        toastLabel.backgroundColor = UIColor(white: 0, alpha: 0.72)
        toastLabel.layer.cornerRadius = 14
        toastLabel.clipsToBounds = true
        toastLabel.numberOfLines = 2
        toastLabel.isHidden = true
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toastLabel)
        NSLayoutConstraint.activate([
            toastLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toastLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -26),
            toastLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -70),
        ])
    }

    private func buildSettingsOverlay() {
        settingsOverlay.translatesAutoresizingMaskIntoConstraints = false
        settingsOverlay.isHidden = true
        view.addSubview(settingsOverlay)
        NSLayoutConstraint.activate([
            settingsOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            settingsOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            settingsOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            settingsOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        backdrop.backgroundColor = UIColor(white: 0, alpha: 0.62)
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(closeSettings)))
        settingsOverlay.addSubview(backdrop)
        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: settingsOverlay.topAnchor),
            backdrop.leadingAnchor.constraint(equalTo: settingsOverlay.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: settingsOverlay.trailingAnchor),
            backdrop.bottomAnchor.constraint(equalTo: settingsOverlay.bottomAnchor),
        ])

        settingsCard.axis = .vertical
        settingsCard.spacing = 10
        settingsCard.isLayoutMarginsRelativeArrangement = true
        settingsCard.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16)
        settingsCard.backgroundColor = UIColor(white: 0.12, alpha: 1)
        settingsCard.layer.cornerRadius = 16
        settingsCard.translatesAutoresizingMaskIntoConstraints = false
        settingsOverlay.addSubview(settingsCard)
        NSLayoutConstraint.activate([
            settingsCard.centerYAnchor.constraint(equalTo: settingsOverlay.centerYAnchor),
            settingsCard.leadingAnchor.constraint(equalTo: settingsOverlay.leadingAnchor, constant: 18),
            settingsCard.trailingAnchor.constraint(equalTo: settingsOverlay.trailingAnchor, constant: -18),
        ])

        let title = UILabel()
        title.text = "连接设置"
        title.textColor = .white
        title.font = .systemFont(ofSize: 16, weight: .semibold)

        hostField.placeholder = "局域网 IP 或域名"
        hostField.textColor = .white
        hostField.backgroundColor = UIColor(white: 0.2, alpha: 1)
        hostField.borderStyle = .roundedRect
        hostField.keyboardType = .URL
        hostField.autocorrectionType = .no
        hostField.autocapitalizationType = .none
        hostField.returnKeyType = .go
        hostField.font = .systemFont(ofSize: 15)
        hostField.clearButtonMode = .whileEditing

        portField.placeholder = "端口"
        portField.textColor = .white
        portField.backgroundColor = UIColor(white: 0.2, alpha: 1)
        portField.borderStyle = .roundedRect
        portField.keyboardType = .numberPad
        portField.font = .systemFont(ofSize: 15)
        portField.translatesAutoresizingMaskIntoConstraints = false
        portField.widthAnchor.constraint(equalToConstant: 78).isActive = true

        let addrRow = UIStackView(arrangedSubviews: [hostField, portField])
        addrRow.axis = .horizontal
        addrRow.spacing = 8

        deviceButton.setTitle("选择设备", for: .normal)
        deviceButton.setTitleColor(.white, for: .normal)
        deviceButton.titleLabel?.font = .systemFont(ofSize: 14)
        deviceButton.backgroundColor = UIColor(white: 0.2, alpha: 1)
        deviceButton.layer.cornerRadius = 8
        deviceButton.contentEdgeInsets = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        deviceButton.contentHorizontalAlignment = .leading
        deviceButton.showsMenuAsPrimaryAction = true
        deviceButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        tokenField.placeholder = "token（走隧道时填）"
        tokenField.textColor = .white
        tokenField.backgroundColor = UIColor(white: 0.2, alpha: 1)
        tokenField.borderStyle = .roundedRect
        tokenField.autocorrectionType = .no
        tokenField.autocapitalizationType = .none
        tokenField.font = .systemFont(ofSize: 13)
        tokenField.translatesAutoresizingMaskIntoConstraints = false
        tokenField.widthAnchor.constraint(equalToConstant: 132).isActive = true

        let targetRow = UIStackView(arrangedSubviews: [deviceButton, tokenField])
        targetRow.axis = .horizontal
        targetRow.spacing = 8

        qualitySeg.selectedSegmentIndex = 1
        qualitySeg.selectedSegmentTintColor = UIColor(red: 0.15, green: 0.4, blue: 0.95, alpha: 1)
        qualitySeg.backgroundColor = UIColor(white: 0.2, alpha: 1)
        qualitySeg.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .normal)
        qualitySeg.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .selected)
        qualitySeg.addTarget(self, action: #selector(onQualityChanged), for: .valueChanged)
        qualitySeg.translatesAutoresizingMaskIntoConstraints = false
        qualitySeg.heightAnchor.constraint(equalToConstant: 34).isActive = true

        connectButton.setTitle("连接", for: .normal)
        connectButton.setTitleColor(.white, for: .normal)
        connectButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        connectButton.backgroundColor = UIColor(red: 0.15, green: 0.4, blue: 0.95, alpha: 1)
        connectButton.layer.cornerRadius = 8
        connectButton.contentEdgeInsets = UIEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        connectButton.addTarget(self, action: #selector(toggleConnect), for: .touchUpInside)
        connectButton.translatesAutoresizingMaskIntoConstraints = false
        connectButton.widthAnchor.constraint(equalToConstant: 84).isActive = true
        connectButton.heightAnchor.constraint(equalToConstant: 34).isActive = true

        let actionRow = UIStackView(arrangedSubviews: [qualitySeg, connectButton])
        actionRow.axis = .horizontal
        actionRow.spacing = 8
        actionRow.alignment = .center

        let hint = UILabel()
        hint.text = "画质切换会使画面中断约 10 秒"
        hint.textColor = UIColor(white: 0.55, alpha: 1)
        hint.font = .systemFont(ofSize: 11)
        hint.numberOfLines = 0

        let rotateButton = UIButton(type: .system)
        rotateButton.setTitle("旋转手机屏幕", for: .normal)
        rotateButton.setTitleColor(.white, for: .normal)
        rotateButton.titleLabel?.font = .systemFont(ofSize: 14)
        rotateButton.backgroundColor = UIColor(white: 0.2, alpha: 1)
        rotateButton.layer.cornerRadius = 8
        rotateButton.contentEdgeInsets = UIEdgeInsets(top: 9, left: 12, bottom: 9, right: 12)
        rotateButton.addTarget(self, action: #selector(doRotate), for: .touchUpInside)
        rotateButton.translatesAutoresizingMaskIntoConstraints = false
        rotateButton.heightAnchor.constraint(equalToConstant: 34).isActive = true

        settingsCard.addArrangedSubview(title)
        settingsCard.addArrangedSubview(addrRow)
        settingsCard.addArrangedSubview(targetRow)
        settingsCard.addArrangedSubview(actionRow)
        settingsCard.addArrangedSubview(rotateButton)
        settingsCard.addArrangedSubview(hint)
    }

    // MARK: - 模式

    @objc private func openSettings() {
        setSettings(visible: true)
        reloadDevices()
    }

    @objc private func closeSettings() {
        setSettings(visible: false)
    }

    private func setSettings(visible: Bool) {
        settingsOverlay.isHidden = !visible
        if visible { view.endEditing(false) }
    }

    @objc private func toggleFullscreen() {
        isFullscreen.toggle()
        sideBar.isHidden = isFullscreen
        exitFullscreenButton.isHidden = !isFullscreen
        if isFullscreen { setSettings(visible: false) }
    }

    // MARK: - 连接

    private func resolveHost() -> String? {
        let h = (hostField.text ?? "").trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "/", with: "")
        return h.isEmpty ? nil : h
    }

    private func resolvePort() -> Int {
        Int((portField.text ?? "").trimmingCharacters(in: .whitespaces)) ?? 8080
    }

    private func resolveToken() -> String {
        (tokenField.text ?? "").trimmingCharacters(in: .whitespaces)
    }

    private func reloadDevices() {
        guard let host = resolveHost() else {
            deviceButton.setTitle("先填地址", for: .normal)
            return
        }
        let port = resolvePort()
        var comps = URLComponents(string: "http://\(host):\(port)/api/devices")
        let t = resolveToken()
        if !t.isEmpty { comps?.queryItems = [URLQueryItem(name: "token", value: t)] }
        guard let url = comps?.url else { return }

        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self else { return }
            var items: [(String, String)] = []
            if let data = data,
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for d in arr {
                    guard let serial = d["serial"] as? String,
                          (d["state"] as? String) == "device" else { continue }
                    let model = (d["model"] as? String) ?? "设备"
                    let name = (d["name"] as? String) ?? ""
                    items.append((serial, name.isEmpty ? model : name))
                }
            }
            DispatchQueue.main.async {
                guard !items.isEmpty else {
                    self.deviceButton.setTitle("没找到设备", for: .normal)
                    return
                }
                if self.selectedSerial == nil { self.selectedSerial = items[0].0 }
                let cur = items.first { $0.0 == self.selectedSerial } ?? items[0]
                self.deviceButton.setTitle("\(cur.1) ·\(cur.0.suffix(4))", for: .normal)

                let menus = items.map { (serial, model) -> UIAction in
                    UIAction(title: "\(model) · \(serial.suffix(4))") { _ in
                        self.selectedSerial = serial
                        self.deviceButton.setTitle("\(model) ·\(serial.suffix(4))", for: .normal)
                    }
                }
                self.deviceButton.menu = UIMenu(title: "选择设备", children: menus)
            }
        }.resume()
    }

    @objc private func toggleConnect() {
        if connected {
            wantConnected = false
            client.disconnect()
            connected = false
            updateConnectButton()
            return
        }
        guard let host = resolveHost() else {
            toast("先填电脑的 IP")
            return
        }
        let port = resolvePort()
        UserDefaults.standard.set(host, forKey: "host")
        UserDefaults.standard.set(String(port), forKey: "port")
        UserDefaults.standard.set(resolveToken(), forKey: "token")

        guard let serial = selectedSerial else {
            reloadDevices()
            toast("还没选设备，先确认电脑上 ADB 能看到手机")
            return
        }

        let q = qualityValues[qualitySeg.selectedSegmentIndex]
        wantConnected = true
        client.connect(host: host, port: port, serial: serial, quality: q, token: resolveToken())
        connected = true
        updateConnectButton()
    }

    @objc private func onQualityChanged() {
        UserDefaults.standard.set(qualitySeg.selectedSegmentIndex, forKey: "qualityIndex")
        guard connected, let host = resolveHost(), let serial = selectedSerial else { return }
        let q = qualityValues[qualitySeg.selectedSegmentIndex]
        wantConnected = true
        toast("切换画质中，约 10 秒")
        client.disconnect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self = self else { return }
            self.client.connect(host: host, port: self.resolvePort(), serial: serial, quality: q, token: self.resolveToken())
        }
    }

    private func updateConnectButton() {
        connectButton.setTitle(connected ? "断开" : "连接", for: .normal)
        connectButton.backgroundColor = connected
            ? UIColor(white: 0.3, alpha: 1)
            : UIColor(red: 0.15, green: 0.4, blue: 0.95, alpha: 1)
    }

    // MARK: - 手势

    private func pointInVideo(_ gesture: UIGestureRecognizer) -> CGPoint {
        gesture.location(in: container.videoView)
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        let p = pointInVideo(g)
        let size = container.videoView.bounds.size
        client.sendTouch(phase: 0, point: p, in: size)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            self.client.sendTouch(phase: 1, point: p, in: size)
        }
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        let p = pointInVideo(g)
        let size = container.videoView.bounds.size
        switch g.state {
        case .began:
            client.sendTouch(phase: 0, point: p, in: size)
        case .changed:
            client.sendTouch(phase: 2, point: p, in: size)
        case .ended, .cancelled, .failed:
            client.sendTouch(phase: 1, point: p, in: size)
        default:
            break
        }
    }
    // MARK: - 文字输入 / 截图

    private func toast(_ s: String) {
        toastLabel.text = s
        toastLabel.isHidden = false
        toastLabel.alpha = 1
        toastWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.25, animations: { self?.toastLabel.alpha = 0 }) { _ in
                self?.toastLabel.isHidden = true
            }
        }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: w)
    }

    @objc private func openKeyboard() {
        guard connected else {
            toast("先连接设备")
            return
        }
        let ac = UIAlertController(title: "输入文字", message: "内容会输入到手机当前光标处", preferredStyle: .alert)
        ac.addTextField { tf in
            tf.placeholder = "要输入的文字"
            tf.autocorrectionType = .no
        }
        ac.addAction(UIAlertAction(title: "取消", style: .cancel))
        ac.addAction(UIAlertAction(title: "发送", style: .default) { [weak self, weak ac] _ in
            guard let s = ac?.textFields?.first?.text, !s.isEmpty else { return }
            self?.sendText(s)
        })
        present(ac, animated: true)
    }

    private func sendText(_ s: String) {
        guard let host = resolveHost(), let serial = selectedSerial else { return }
        var items = [
            URLQueryItem(name: "serial", value: serial),
            URLQueryItem(name: "s", value: s),
        ]
        let t = resolveToken()
        if !t.isEmpty { items.append(URLQueryItem(name: "token", value: t)) }
        var comps = URLComponents(string: "http://\(host):\(resolvePort())/api/text")
        comps?.queryItems = items
        guard let url = comps?.url else { return }
        toast("发送中…")
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self else { return }
            var msg = "已发送"
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["ok"] as? Bool) == false {
                msg = "失败：" + ((obj["error"] as? String) ?? "请检查投屏连接")
            } else if data == nil {
                msg = "发送失败"
            } else if let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let how = obj["method"] as? String, how == "clipboard" {
                msg = "已通过剪贴板粘贴"
            }
            DispatchQueue.main.async { self.toast(msg) }
        }.resume()
    }

    @objc private func doShot() {
        guard let host = resolveHost(), let serial = selectedSerial else {
            toast("先连接设备")
            return
        }
        var items = [URLQueryItem(name: "serial", value: serial)]
        let t = resolveToken()
        if !t.isEmpty { items.append(URLQueryItem(name: "token", value: t)) }
        var comps = URLComponents(string: "http://\(host):\(resolvePort())/api/shot")
        comps?.queryItems = items
        guard let url = comps?.url else { return }
        toast("正在截图…")
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self else { return }
            guard let data = data, let img = UIImage(data: data) else {
                DispatchQueue.main.async { self.toast("截图失败") }
                return
            }
            UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
            DispatchQueue.main.async { self.toast("截图已存相册") }
        }.resume()
    }

    // MARK: - 按键

    @objc private func doBack() { client.sendBack() }
    @objc private func doHome() { client.sendHome() }
    @objc private func doRecents() { client.sendRecents() }
    @objc private func doPower() { client.sendPower() }
    @objc private func doVolUp() { client.sendVolumeUp() }
    @objc private func doVolDown() { client.sendVolumeDown() }

    @objc private func doRotate() {
        guard connected else {
            toast("先连接设备")
            return
        }
        client.sendRotate()
    }
}
