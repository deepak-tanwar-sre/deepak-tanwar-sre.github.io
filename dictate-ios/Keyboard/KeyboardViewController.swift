import UIKit

/// The Dictate keyboard. iOS does not allow keyboards to use the microphone, so this keyboard is a
/// remote control: it tells the main Dictate app (running in the background) to record/stop, then
/// types the transcript into whatever text field is active (WhatsApp, Notes, Mail…).
final class KeyboardViewController: UIInputViewController {
    private enum UIState { case needsFullAccess, needsApp, ready, recording, transcribing }

    private let statusLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private var nextKeyboardButton: UIButton?
    private var appAlive = false
    private var pingWork: DispatchWorkItem?
    private var deleteTimer: Timer?
    private var state: UIState = .needsApp { didSet { render(); updatePolling() } }
    /// When we last sent start/stop. App status older than this is ignored (prevents the UI
    /// flipping back to "ready" before the app has processed our command).
    private var lastCommandAt: Double = 0
    private var pollTimer: Timer?

    /// Only insert results we asked for, and never the same one twice.
    private var awaitingResult: Bool {
        get { UserDefaults.standard.bool(forKey: "awaiting") }
        set { UserDefaults.standard.set(newValue, forKey: "awaiting") }
    }
    private var lastInsertedId: String {
        get { UserDefaults.standard.string(forKey: "lastInsertedId") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "lastInsertedId") }
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        let darwin = DarwinObserver.shared
        darwin.observe(DictateIPC.pong) { [weak self] in self?.appDidAnswer() }
        darwin.observe(DictateIPC.state) { [weak self] in self?.syncFromApp() }
        darwin.observe(DictateIPC.result) { [weak self] in self?.handleResult() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refresh()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// While waiting for the app, check the shared status ~3×/s. App→keyboard notifications turned
    /// out to be unreliable, so this is the dependable path for typing the result.
    private func updatePolling() {
        let waiting = state == .recording || state == .transcribing || awaitingResult
        if waiting, pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleResult()
                    self?.syncFromApp()
                }
            }
        } else if !waiting {
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }

    override func viewWillLayoutSubviews() {
        nextKeyboardButton?.isHidden = !needsInputModeSwitchKey
        super.viewWillLayoutSubviews()
    }

    private func refresh() {
        guard hasFullAccess else { state = .needsFullAccess; return }
        handleResult()   // a transcript may have arrived while we were hidden
        syncFromApp()
        ping()
    }

    // MARK: Talking to the app

    private func ping() {
        appAlive = false
        DictateIPC.post(DictateIPC.ping)
        pingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.appAlive, self.state != .needsFullAccess else { return }
            if SharedStore.appIsAlive() { self.appDidAnswer(); return }   // heartbeat says it's running
            self.state = .needsApp
        }
        pingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
        // Ping twice: the first Darwin notification can be missed while the app is waking up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            if self?.appAlive == false { DictateIPC.post(DictateIPC.ping) }
        }
    }

    private func appDidAnswer() {
        appAlive = true
        pingWork?.cancel()
        if state == .needsApp { state = .ready }
        syncFromApp()
    }

    private func syncFromApp() {
        guard hasFullAccess, let p = SharedStore.read() else { return }
        // Ignore status written before our last command: the app hasn't processed it yet.
        if (p.phaseChangedAt ?? p.updatedAt) < lastCommandAt { return }
        if !p.sessionActive { if !appAlive { state = .needsApp }; return }
        appAlive = true
        switch p.phase {
        case "recording": state = .recording
        case "transcribing": state = .transcribing
        default: state = .ready
        }
    }

    private func handleResult() {
        guard hasFullAccess, let p = SharedStore.read() else { return }
        guard awaitingResult, !p.resultId.isEmpty, p.resultId != lastInsertedId else { return }
        lastInsertedId = p.resultId
        awaitingResult = false
        if !p.text.isEmpty {
            insert(p.text)
            SharedStore.writeAck(p.resultId)
            flash("Inserted ✓")
        } else if let err = p.error {
            flash(err)
        }
        if p.sessionActive { state = .ready }
    }

    private func insert(_ text: String) {
        let proxy = textDocumentProxy
        var t = text
        if let before = proxy.documentContextBeforeInput, let last = before.last, !last.isWhitespace {
            t = " " + t   // keep a space between previous text and the new dictation
        }
        proxy.insertText(t)
    }

    // MARK: Actions

    @objc private func micTapped() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        switch state {
        case .needsFullAccess:
            flash("Settings → Keyboards → Dictate → Allow Full Access")
        case .needsApp:
            awaitingResult = true
            // Last check before switching apps: if the session is alive, record right here.
            statusLabel.text = "Connecting…"
            DictateIPC.post(DictateIPC.ping)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                if self.appAlive || SharedStore.appIsAlive() {
                    self.appAlive = true
                    SharedStore.writeContext(self.textDocumentProxy.documentContextBeforeInput ?? "")
                    self.lastCommandAt = Date().timeIntervalSince1970
                    DictateIPC.post(DictateIPC.start)
                    self.state = .recording
                } else {
                    SharedStore.writeContext(self.textDocumentProxy.documentContextBeforeInput ?? "")
                    self.openApp()   // session ended: app opens and starts listening, then come back
                }
            }
        case .ready:
            awaitingResult = true
            SharedStore.writeContext(textDocumentProxy.documentContextBeforeInput ?? "")
            lastCommandAt = Date().timeIntervalSince1970
            DictateIPC.post(DictateIPC.start)
            state = .recording
        case .recording:
            lastCommandAt = Date().timeIntervalSince1970
            DictateIPC.post(DictateIPC.stop)
            state = .transcribing
        case .transcribing:
            break
        }
    }

    /// Keyboards can't call UIApplication.open directly; walk the responder chain to the app object.
    private func openApp() {
        guard let url = NSURL(string: "\(DictateIPC.urlScheme)://start") else { return }
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let r = responder {
            if r is UIApplication, r.responds(to: selector) {
                typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let fn = unsafeBitCast(r.method(for: selector), to: OpenURL.self)
                fn(r, selector, url, NSDictionary(), nil)
                return
            }
            responder = r.next
        }
        flash("Open the Dictate app once, then come back")
    }

    @objc private func spaceTapped() { textDocumentProxy.insertText(" ") }
    @objc private func returnTapped() { textDocumentProxy.insertText("\n") }

    @objc private func deleteDown() {
        textDocumentProxy.deleteBackward()
        deleteTimer?.invalidate()
        deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.textDocumentProxy.deleteBackward() }
                }
            }
        }
    }
    @objc private func deleteUp() { deleteTimer?.invalidate(); deleteTimer = nil }

    // MARK: UI

    private func buildUI() {
        guard let root = inputView else { return }
        let height = root.heightAnchor.constraint(equalToConstant: 250)
        height.priority = UILayoutPriority(999)
        height.isActive = true

        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 2

        var mic = UIButton.Configuration.filled()
        mic.cornerStyle = .capsule
        mic.image = UIImage(systemName: "mic.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .semibold))
        micButton.configuration = mic
        micButton.addTarget(self, action: #selector(micTapped), for: .touchUpInside)
        micButton.accessibilityLabel = "Dictate"
        micButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            micButton.widthAnchor.constraint(equalToConstant: 96),
            micButton.heightAnchor.constraint(equalToConstant: 96),
        ])

        let globe = key(image: "globe")
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        nextKeyboardButton = globe
        let space = key(title: "space")
        space.addTarget(self, action: #selector(spaceTapped), for: .touchUpInside)
        let delete = key(image: "delete.left")
        delete.addTarget(self, action: #selector(deleteDown), for: .touchDown)
        delete.addTarget(self, action: #selector(deleteUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        let ret = key(image: "return")
        ret.addTarget(self, action: #selector(returnTapped), for: .touchUpInside)

        let bottom = UIStackView(arrangedSubviews: [globe, space, delete, ret])
        bottom.spacing = 6
        bottom.distribution = .fill
        space.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for b in [globe, delete, ret] {
            b.widthAnchor.constraint(equalToConstant: 56).isActive = true
        }

        let stack = UIStackView(arrangedSubviews: [statusLabel, micButton, bottom])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -6),
            bottom.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            bottom.heightAnchor.constraint(equalToConstant: 44),
            statusLabel.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
        render()
    }

    private func key(title: String? = nil, image: String? = nil) -> UIButton {
        var c = UIButton.Configuration.gray()
        c.title = title
        if let image { c.image = UIImage(systemName: image) }
        c.baseForegroundColor = .label
        let b = UIButton(configuration: c)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    private func render() {
        var c = micButton.configuration ?? .filled()
        let symbol: String
        switch state {
        case .needsFullAccess:
            statusLabel.text = "Turn on Allow Full Access for Dictate in Settings → Keyboards"
            c.baseBackgroundColor = .systemGray; symbol = "mic.slash.fill"
        case .needsApp:
            statusLabel.text = SharedStore.read()?.sessionActive == true
                ? "iOS paused the Dictate app. Tap to reopen it once, then come back"
                : "Tap to start a session (opens Dictate once, then come back here)"
            c.baseBackgroundColor = .systemIndigo; symbol = "mic.fill"
        case .ready:
            statusLabel.text = "Tap to dictate"
            c.baseBackgroundColor = .systemIndigo; symbol = "mic.fill"
        case .recording:
            statusLabel.text = "Listening… tap to finish"
            c.baseBackgroundColor = .systemRed; symbol = "stop.fill"
        case .transcribing:
            statusLabel.text = "Transcribing on device…"
            c.baseBackgroundColor = .systemOrange; symbol = "hourglass"
        }
        c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .semibold))
        micButton.configuration = c
    }

    private func flash(_ message: String) {
        statusLabel.text = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.render() }
    }
}
