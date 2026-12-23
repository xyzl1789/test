import UIKit

/// Settings ▸ Environment ▸ iSH。环境归档只在用户点击下载后进入数据目录。
final class IshSettingsController: UITableViewController {
    private var settings = IshSettings.current
    private let store = IshEnvironmentStore()
    private var status = IshEnvironmentStore().status()
    private var task: Task<Void, Never>?

    private let enabledSwitch = UISwitch()
    private let versionField = UITextField()
    private let urlField = UITextField()
    private let digestField = UITextField()
    private let dataField = UITextField()
    private let sourceField = UITextField()
    private let directoryField = UITextField()
    private let commandField = UITextField()
    private let environmentView = UITextView()
    private let statusLabel = UILabel()
    private let progress = UIProgressView(progressViewStyle: .default)
    private let downloadButton = UIButton(type: .system)
    private let resetButton = UIButton(type: .system)
    private let terminalButton = UIButton(type: .system)

    init() { super.init(style: .insetGrouped) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "iSH"
        navigationItem.backButtonDisplayMode = .minimal
        tableView.backgroundColor = .systemGroupedBackground
        tableView.keyboardDismissMode = .onDrag
        tableView.tableHeaderView = makeHeader()
        tableView.tableFooterView = makeFooter()
        fillFields()
        updateStatus()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        status = store.status()
        updateStatus()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        saveFields()
        task?.cancel()
    }

    private func makeHeader() -> UIView {
        let root = UIStackView()
        root.axis = .vertical
        root.spacing = 12
        root.alignment = .fill
        root.layoutMargins = UIEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        root.isLayoutMarginsRelativeArrangement = true
        root.addArrangedSubview(label("iSH / Alpine 用户空间" , style: .headline))
        root.addArrangedSubview(label("首版只提供隔离的环境管理和终端入口。真实 iSH guest runtime 适配器尚未随本项目分发，未安装完整 Linux 环境。", style: .subheadline))
        let toggle = UIStackView()
        toggle.axis = .horizontal
        toggle.addArrangedSubview(label("ish 总开关", style: .body))
        toggle.addArrangedSubview(UIView())
        enabledSwitch.addAction(UIAction { [weak self] _ in self?.saveFields() }, for: .valueChanged)
        enabledSwitch.accessibilityLabel = "ish 总开关"
        toggle.addArrangedSubview(enabledSwitch)
        root.addArrangedSubview(toggle)
        root.addArrangedSubview(statusLabel)
        progress.isHidden = true
        root.addArrangedSubview(progress)
        for button in [downloadButton, terminalButton, resetButton] {
            button.heightAnchor.constraint(equalToConstant: 40).isActive = true
        }
        downloadButton.setTitle("下载 / 重试环境", for: .normal)
        terminalButton.setTitle("打开独立 iSH 终端", for: .normal)
        resetButton.setTitle("清理并重置环境", for: .normal)
        downloadButton.addAction(UIAction { [weak self] _ in self?.download() }, for: .touchUpInside)
        terminalButton.addAction(UIAction { [weak self] _ in self?.openTerminal() }, for: .touchUpInside)
        resetButton.addAction(UIAction { [weak self] _ in self?.reset() }, for: .touchUpInside)
        downloadButton.accessibilityLabel = "下载或重试 iSH 环境"
        terminalButton.accessibilityLabel = "打开独立 iSH 终端"
        resetButton.accessibilityLabel = "清理并重置 iSH 环境"
        root.addArrangedSubview(downloadButton)
        root.addArrangedSubview(terminalButton)
        root.addArrangedSubview(resetButton)
        root.translatesAutoresizingMaskIntoConstraints = false
        let container = UIView()
        container.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            root.topAnchor.constraint(equalTo: container.topAnchor),
            root.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func makeFooter() -> UIView {
        let label = UILabel()
        label.text = "环境下载文件保存在 ish 数据目录中。下载前必须填写版本、URL 和 SHA-256；归档不会进入安装包。"
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = .secondaryLabel
        label.frame = CGRect(x: 20, y: 0, width: view.bounds.width - 40, height: 70)
        return label
    }

    private func label(_ text: String, style: UIFont.TextStyle) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: style)
        label.numberOfLines = 0
        label.textColor = .secondaryLabel
        return label
    }

    private func field(_ title: String, _ field: UITextField, placeholder: String = "") -> UIView {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 4
        stack.addArrangedSubview(label(title, style: .footnote))
        field.placeholder = placeholder
        field.borderStyle = .roundedRect
        field.clearButtonMode = .whileEditing
        field.autocorrectionType = .no
        stack.addArrangedSubview(field)
        return stack
    }

    private func makeEnvironmentEditor() -> UIView {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 4
        stack.addArrangedSubview(label("环境变量", style: .footnote))
        environmentView.font = .preferredFont(forTextStyle: .body)
        environmentView.layer.borderWidth = 0.5
        environmentView.layer.borderColor = UIColor.separator.cgColor
        environmentView.layer.cornerRadius = 8
        environmentView.heightAnchor.constraint(equalToConstant: 96).isActive = true
        environmentView.autocorrectionType = .no
        stack.addArrangedSubview(environmentView)
        return stack
    }

    private func fillFields() {
        enabledSwitch.isOn = settings.enabled
        versionField.text = settings.environmentVersion
        urlField.text = settings.environmentURL
        digestField.text = settings.expectedSHA256
        dataField.text = settings.dataDirectory
        sourceField.text = settings.softwareSource
        directoryField.text = settings.workingDirectory
        commandField.text = settings.startupCommand
        environmentView.text = settings.environmentVariables.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n")
    }

    private func saveFields() {
        settings.enabled = enabledSwitch.isOn
        settings.environmentVersion = versionField.text ?? ""
        settings.environmentURL = urlField.text ?? ""
        settings.expectedSHA256 = digestField.text ?? ""
        settings.dataDirectory = dataField.text ?? ""
        settings.softwareSource = sourceField.text ?? ""
        settings.workingDirectory = directoryField.text ?? ""
        settings.startupCommand = commandField.text ?? ""
        settings.environmentVariables = environmentView.text
            .split(whereSeparator: \.isNewline)
            .reduce(into: [:]) { result, line in
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2, !parts[0].isEmpty else { return }
                result[parts[0]] = parts[1]
            }
        settings.save()
    }

    private func updateStatus() {
        let detail = status.version.map { "版本 \($0)" } ?? "未安装环境"
        statusLabel.text = "状态：\(status.userMessage) · \(detail)"
        statusLabel.textColor = switch status.state {
        case .nativeUnavailable, .failed: .systemRed
        case .launchable: .systemGreen
        default: .secondaryLabel
        }
        terminalButton.isEnabled = settings.enabled && status.isLaunchable
        resetButton.isEnabled = status.state != .notConfigured && status.state != .nativeUnavailable
    }

    private func download() {
        saveFields()
        guard let manifest = settings.manifest else {
            presentMessage(title: "无法下载", message: IshEnvironmentError.notConfigured.localizedDescription)
            return
        }
        task?.cancel()
        status = IshEnvironmentStatus(state: .downloading, version: manifest.version, digest: manifest.sha256)
        progress.isHidden = false
        progress.progress = 0
        updateStatus()
        task = Task { [weak self] in
            do {
                _ = try await self?.store.install(manifest) { downloaded, total in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if let total, total > 0 { progress.progress = Float(downloaded) / Float(total) }
                        statusLabel.text = "下载中：\(ByteCountFormatter.string(fromByteCount: downloaded, countStyle: .file))"
                    }
                }
                guard !Task.isCancelled, let self else { return }
                status = store.status()
                progress.isHidden = true
                updateStatus()
            } catch {
                guard !Task.isCancelled, let self else { return }
                status = IshEnvironmentStatus(state: .failed, version: manifest.version, digest: manifest.sha256, message: error.localizedDescription)
                progress.isHidden = true
                updateStatus()
                presentMessage(title: "iSH 环境下载失败", message: error.localizedDescription)
            }
        }
    }

    private func reset() {
        do {
            try store.reset()
            status = IshEnvironmentStatus(state: .reset)
            updateStatus()
        } catch {
            presentMessage(title: "无法重置", message: error.localizedDescription)
        }
    }

    private func openTerminal() {
        saveFields()
        guard status.isLaunchable else {
            presentMessage(title: "iSH 尚未就绪", message: status.userMessage)
            return
        }
        IshTerminalPresenter.open(settings: settings, from: self)
    }
}

extension IshSettingsController {
    override func numberOfSections(in _: UITableView) -> Int { 1 }

    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { 9 }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "ish-field") ?? UITableViewCell(style: .default, reuseIdentifier: "ish-field")
        let content: UIView
        switch indexPath.row {
        case 0: content = field("环境版本", versionField, placeholder: "Alpine 3.x")
        case 1: content = field("环境下载地址", urlField, placeholder: "https://…/alpine.archive")
        case 2: content = field("完整性 SHA-256", digestField, placeholder: "64 位十六进制")
        case 3: content = field("数据目录", dataField, placeholder: IshSettings.defaultDataDirectory)
        case 4: content = field("软件源", sourceField, placeholder: "https://…/apk/")
        case 5: content = field("工作目录", directoryField, placeholder: "/root")
        case 6: content = field("启动命令", commandField, placeholder: "/bin/sh")
        case 7: content = makeEnvironmentEditor()
        default: content = label("保存后会在独立 iSH 终端入口中使用这些配置。", style: .footnote)
        }
        cell.contentView.subviews.forEach { $0.removeFromSuperview() }
        cell.contentView.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.trailingAnchor),
            content.topAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.topAnchor, constant: 6),
            content.bottomAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.bottomAnchor, constant: -6),
        ])
        return cell
    }
}
