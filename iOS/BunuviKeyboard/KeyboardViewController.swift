import BunuviShared
import UIKit

/// Lightweight custom keyboard UI (~50 MB RAM budget: links BunuviShared only, never ML weights).
/// Bounces to the Bunuvi companion app to record & transcribe locally, then inserts finished text
/// from the shared App Group handoff store straight into `textDocumentProxy`.
final class KeyboardViewController: UIInputViewController {
    private let handoffStore = DictationHandoffStore()
    private let vocabularyStore = SharedVocabularyStore()

    private let statusLabel = UILabel()
    private let dictateButton = UIButton(type: .system)
    private let globeButton = UIButton(type: .system)
    private let spaceButton = UIButton(type: .system)
    private let deleteButton = UIButton(type: .system)
    private let returnButton = UIButton(type: .system)
    private var heightConstraint: NSLayoutConstraint?

    override func viewDidLoad() {
        super.viewDidLoad()
        configureUI()
        registerDarwinObserver()
    }

    deinit {
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateHeight()
        consumePendingTranscriptIfAvailable()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        consumePendingTranscriptIfAvailable()
    }

    private func configureUI() {
        view.backgroundColor = .secondarySystemBackground

        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.text = "On-device voice dictation"
        statusLabel.numberOfLines = 2

        var dictateConfig = UIButton.Configuration.filled()
        dictateConfig.title = "Dictate with Bunuvi"
        dictateConfig.image = UIImage(systemName: "mic.fill")
        dictateConfig.imagePadding = 8
        dictateConfig.cornerStyle = .large
        dictateConfig.baseBackgroundColor = .systemTeal
        dictateConfig.baseForegroundColor = .white
        dictateButton.configuration = dictateConfig
        dictateButton.addTarget(self, action: #selector(handleDictateTapped), for: .touchUpInside)

        configureUtilityButton(globeButton, systemImage: "globe", title: nil, action: #selector(UIInputViewController.handleInputModeList(from:with:)))
        configureUtilityButton(spaceButton, systemImage: nil, title: "space", action: #selector(handleSpaceTapped))
        configureUtilityButton(deleteButton, systemImage: "delete.left", title: nil, action: #selector(handleDeleteTapped))
        configureUtilityButton(returnButton, systemImage: "return", title: nil, action: #selector(handleReturnTapped))

        let bottomRow = UIStackView(arrangedSubviews: [globeButton, spaceButton, deleteButton, returnButton])
        bottomRow.axis = .horizontal
        bottomRow.spacing = 8
        bottomRow.distribution = .fill

        globeButton.widthAnchor.constraint(equalToConstant: 48).isActive = true
        deleteButton.widthAnchor.constraint(equalToConstant: 56).isActive = true
        returnButton.widthAnchor.constraint(equalToConstant: 64).isActive = true
        bottomRow.heightAnchor.constraint(equalToConstant: 42).isActive = true
        dictateButton.heightAnchor.constraint(equalToConstant: 48).isActive = true

        let container = UIStackView(arrangedSubviews: [statusLabel, dictateButton, bottomRow])
        container.axis = .vertical
        container.spacing = 10
        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container)

        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            container.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
            container.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])
    }

    private func configureUtilityButton(
        _ button: UIButton,
        systemImage: String?,
        title: String?,
        action: Selector
    ) {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = .systemBackground
        config.baseForegroundColor = .label
        config.cornerStyle = .medium
        config.title = title
        if let systemImage {
            config.image = UIImage(systemName: systemImage)
        }
        button.configuration = config
        if action == #selector(UIInputViewController.handleInputModeList(from:with:)) {
            button.addTarget(self, action: action, for: .allTouchEvents)
        } else {
            button.addTarget(self, action: action, for: .touchUpInside)
        }
    }

    private func updateHeight() {
        if heightConstraint == nil {
            let constraint = view.heightAnchor.constraint(equalToConstant: 158)
            constraint.priority = .required
            constraint.isActive = true
            heightConstraint = constraint
        }
    }

    @objc private func handleDictateTapped() {
        let request = handoffStore.beginRequest()
        statusLabel.text = "Opening Bunuvi…"
        let url = BunuviSharedConstants.dictateURL(requestID: request.id)
        openCompanionApp(url)
    }

    @objc private func handleSpaceTapped() {
        textDocumentProxy.insertText(" ")
    }

    @objc private func handleDeleteTapped() {
        textDocumentProxy.deleteBackward()
    }

    @objc private func handleReturnTapped() {
        textDocumentProxy.insertText("\n")
    }

    private func consumePendingTranscriptIfAvailable() {
        let snapshot = handoffStore.currentSnapshot()
        if let result = handoffStore.consumePendingResult() {
            if let error = result.errorMessage, !error.isEmpty {
                statusLabel.text = error
                return
            }
            let cleaned = vocabularyStore.apply(to: result.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else {
                statusLabel.text = "No speech detected"
                return
            }
            let inserted = formattedInsertionText(cleaned, beforeContext: textDocumentProxy.documentContextBeforeInput)
            textDocumentProxy.insertText(inserted)
            let langSuffix = result.languageLabel.map { " (\($0))" } ?? ""
            statusLabel.text = "Inserted dictation\(langSuffix)"
            return
        }

        switch snapshot.state {
        case .recording:
            statusLabel.text = "Listening in Bunuvi…"
        case .transcribing:
            statusLabel.text = "Transcribing in Bunuvi…"
        case .idle, .ready, .failed:
            break
        }
    }

    private func formattedInsertionText(_ text: String, beforeContext: String?) -> String {
        guard let before = beforeContext, let last = before.last, !last.isWhitespace else {
            return text
        }
        return " \(text)"
    }

    private func openCompanionApp(_ url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            let openSelector = NSSelectorFromString("openURL:")
            if current.responds(to: openSelector) {
                current.perform(openSelector, with: url)
                return
            }
            responder = current.next
        }
        extensionContext?.open(url)
    }

    private func registerDarwinObserver() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, rawObserver, _, _, _ in
                guard let rawObserver else { return }
                let controller = Unmanaged<KeyboardViewController>.fromOpaque(rawObserver).takeUnretainedValue()
                DispatchQueue.main.async {
                    controller.consumePendingTranscriptIfAvailable()
                }
            },
            BunuviSharedConstants.darwinResultNotification as CFString,
            nil,
            .deliverImmediately
        )
    }
}
