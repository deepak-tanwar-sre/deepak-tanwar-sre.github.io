import UIKit

/// The Dictate keyboard. iOS does not allow keyboards to use the microphone, so this keyboard is a
/// remote control for the Dictate app (running in the background): it calls the app's local
/// server (127.0.0.1) to start/stop recording, gets the transcript back in the reply, and types it
/// into whatever text field is active (WhatsApp, Notes, Mail…).
final class KeyboardViewController: UIInputViewController {
    private enum UIState { case needsFullAccess, needsApp, ready, recording, transcribing }

    private let statusLabel = UILabel()
    private let micButton = UIButton(type: .system)
    private var nextKeyboardButton: UIButton?
    private var deleteTimer: Timer?
    private var state: UIState = .needsApp { didSet { render() } }

    /// Set when we opened the app to record; the transcript is fetched from `/last` when we return.
    private var awaitingFromApp: Bool {
        get { UserDefaults.standard.bool(forKey: "awaitingFromApp") }
        set { UserDefaults.standard.set(newValue, forKey: "awaitingFromApp") }
    }
    private var lastInsertedId: String {
        get { UserDefaults.standard.string(forKey: "lastInsertedId") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "lastInsertedId") }
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refresh()
    }

    override func viewWillLayoutSubviews() {
        nextKeyboardButton?.isHidden = !needsInputModeSwitchKey
        super.viewWillLayoutSubviews()
    }

    /// Ask the app for its status (and pick up a transcript made while we were away).
    private func refresh() {
        guard hasFullAccess else { state = .needsFullAccess; return }
        Task {
            guard let status = await LocalLink.call("/status", timeout: 1.0) else {
                state = .needsApp
                return
            }
            if awaitingFromApp, status.phase == "idle", let last = await LocalLink.call("/last", timeout: 1.0) {
                deliver(last)
            }
            apply(status)
        }
    }

    private func apply(_ status: LocalLink.Reply) {
        switch status.phase {
        case "recording": state = .recording
        case "transcribing": state = .transcribing
        default: state = status.session ? .ready : .needsApp
        }
        if !status.ready && state == .ready { flash("Dictate is still loading. Open it to check") }
    }

    /// Type a transcript (once per result).
    private func deliver(_ reply: LocalLink.Reply) {
        awaitingFromApp = false
        guard !reply.resultId.isEmpty, reply.resultId != lastInsertedId else { return }
        lastInsertedId = reply.resultId
        if !reply.text.isEmpty {
            insert(reply.text)
            flash("Inserted ✓")
        } else if let err = reply.error {
            flash(err)
        }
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
        case .needsApp, .ready:
            start()
        case .recording:
            stop()
        case .transcribing:
            break
        }
    }

    private func start() {
        let context = String((textDocumentProxy.documentContextBeforeInput ?? "").suffix(300))
        state = .recording   // instant feedback
        Task {
            if let reply = await LocalLink.call("/start", query: ["ctx": context], timeout: 2.0) {
                if reply.ok {
                    state = .recording
                } else {
                    flash(reply.error ?? "Couldn't start")
                    apply(reply)
                }
            } else {
                // App isn't running (iOS closed it or no session): open it once. It starts listening;
                // come back here, speak, tap stop.
                awaitingFromApp = true
                state = .needsApp
                openApp()
            }
        }
    }

    private func stop() {
        state = .transcribing
        Task {
            // The reply arrives when transcription is done and contains the text.
            if let reply = await LocalLink.call("/stop", timeout: 45) {
                deliver(reply)
                apply(reply)
            } else {
                flash("Lost connection to Dictate. Open it once and try again")
                state = .needsApp
            }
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
            statusLabel.text = "Tap to start (opens Dictate once, then come back here and speak)"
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
