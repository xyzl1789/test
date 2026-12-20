import ApelinCore
import PhotosUI
import UIKit

/// 新建或编辑一张角色卡：名称、绑定模型、头像（内置占位图标或相册图片）与人设提示词。
final class CharacterEditorController: UIViewController, UITextViewDelegate, PHPickerViewControllerDelegate {
    private let store = CharacterStore(root: DataFolder.app.root)
    private var card: CharacterCard
    private let isNew: Bool
    var onSaved: (() -> Void)?

    private let nameField = UITextField()
    private let modelField = UITextField()
    private let personaView = UITextView()
    private let avatarView = UIImageView()
    private let avatarButton = UIButton(type: .system)
    private let personaCounter = UILabel()
    private let scrollView = UIScrollView()

    private var pendingAvatarData: Data?
    private var selectedSymbol: String?
    private var selectedImageFilename: String?

    init(card: CharacterCard, isNew: Bool) {
        self.card = card
        self.isNew = isNew
        selectedSymbol = card.avatarSymbol
        selectedImageFilename = card.avatarImage
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(card:isNew:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = isNew ? "新建角色卡" : card.name
        navigationItem.backButtonDisplayMode = .minimal
        view.backgroundColor = .systemGroupedBackground
        view.tintColor = .systemBlue

        let save = UIBarButtonItem(title: "保存", style: .done, target: self, action: #selector(saveTapped))
        save.accessibilityLabel = "保存角色卡"
        navigationItem.rightBarButtonItem = save
        if isNew {
            let cancel = UIBarButtonItem(title: "取消", style: .plain, target: self, action: #selector(cancelTapped))
            cancel.accessibilityLabel = "取消"
            navigationItem.leftBarButtonItem = cancel
        }

        configureViews()
        layoutViews()
        refreshAvatar()
        refreshCounter()
    }

    private func configureViews() {
        nameField.text = card.name
        nameField.placeholder = "角色名称，例如 小助手"
        nameField.font = .preferredFont(forTextStyle: .body)
        nameField.adjustsFontForContentSizeCategory = true
        nameField.borderStyle = .roundedRect
        nameField.clearButtonMode = .whileEditing
        nameField.returnKeyType = .next
        nameField.accessibilityLabel = "角色名称"
        nameField.accessibilityHint = "最多 \(CharacterStore.maximumNameLength) 个字符，不能换行"

        modelField.text = card.model ?? ""
        modelField.placeholder = "可选的模型 ID；留空则沿用会话当前模型"
        modelField.font = .preferredFont(forTextStyle: .body)
        modelField.adjustsFontForContentSizeCategory = true
        modelField.borderStyle = .roundedRect
        modelField.clearButtonMode = .whileEditing
        modelField.autocapitalizationType = .none
        modelField.autocorrectionType = .no
        modelField.spellCheckingType = .no
        modelField.accessibilityLabel = "绑定模型"

        personaView.text = card.persona
        personaView.font = .preferredFont(forTextStyle: .body)
        personaView.adjustsFontForContentSizeCategory = true
        personaView.backgroundColor = .secondarySystemGroupedBackground
        personaView.layer.cornerRadius = 12
        personaView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        personaView.delegate = self
        personaView.autocorrectionType = .no
        personaView.accessibilityLabel = "人设提示词"
        personaView.accessibilityHint = "该角色发言时作为系统提示词的一部分"

        avatarView.contentMode = .scaleAspectFill
        avatarView.clipsToBounds = true
        avatarView.layer.cornerRadius = 12
        avatarView.backgroundColor = .secondarySystemGroupedBackground
        avatarView.tintColor = .secondaryLabel
        avatarView.isAccessibilityElement = false

        avatarButton.showsMenuAsPrimaryAction = true
        avatarButton.setTitle("选择头像", for: .normal)
        avatarButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        avatarButton.titleLabel?.adjustsFontForContentSizeCategory = true
        avatarButton.accessibilityLabel = "选择头像"
        avatarButton.menu = avatarMenu()

        personaCounter.font = .preferredFont(forTextStyle: .footnote)
        personaCounter.adjustsFontForContentSizeCategory = true
        personaCounter.textColor = .secondaryLabel
    }

    private func layoutViews() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.keyboardDismissMode = .interactive
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        let avatarRow = UIStackView(arrangedSubviews: [avatarView, avatarButton])
        avatarRow.axis = .horizontal
        avatarRow.alignment = .center
        avatarRow.spacing = 16
        NSLayoutConstraint.activate([
            avatarView.widthAnchor.constraint(equalToConstant: 56),
            avatarView.heightAnchor.constraint(equalToConstant: 56),
        ])

        let stack = UIStackView(arrangedSubviews: [
            Self.label("角色名称"),
            nameField,
            Self.label("绑定模型（可选）"),
            modelField,
            Self.label("头像"),
            avatarRow,
            Self.label("人设提示词"),
            personaView,
            personaCounter,
        ])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 10
        stack.setCustomSpacing(18, after: nameField)
        stack.setCustomSpacing(18, after: modelField)
        stack.setCustomSpacing(18, after: avatarRow)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            nameField.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            modelField.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            personaView.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])
    }

    private static func label(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        return label
    }

    private func avatarMenu() -> UIMenu {
        var children: [UIMenuElement] = CharacterStore.builtinAvatarSymbols.map { symbol in
            UIAction(
                title: symbolDisplayName(symbol),
                image: UIImage(systemName: symbol),
                state: selectedSymbol == symbol && pendingAvatarData == nil ? .on : .off,
            ) { [weak self] _ in
                guard let self else { return }
                selectedSymbol = symbol
                pendingAvatarData = nil
                selectedImageFilename = nil
                avatarButton.menu = avatarMenu()
                refreshAvatar()
            }
        }
        children.append(UIAction(
            title: "从相册选择图片…",
            image: UIImage(systemName: "photo.on.rectangle"),
            state: pendingAvatarData != nil || selectedImageFilename != nil ? .on : .off,
        ) { [weak self] _ in
            self?.pickPhoto()
        })
        return UIMenu(children: children)
    }

    private func symbolDisplayName(_ symbol: String) -> String {
        switch symbol {
        case "person.crop.circle": return "默认人物"
        case "star.circle": return "星星"
        case "face.smiling": return "笑脸"
        case "pawprint.circle": return "爪印"
        case "bolt.circle": return "闪电"
        case "book.circle": return "书本"
        case "heart.circle": return "爱心"
        case "globe": return "地球"
        default: return symbol
        }
    }

    private func refreshAvatar() {
        if let data = pendingAvatarData, let image = UIImage(data: data) {
            avatarView.image = image
            avatarView.contentMode = .scaleAspectFill
            return
        }
        if let filename = selectedImageFilename {
            let url = store.avatarsDirectory.appendingPathComponent(filename)
            if let image = UIImage(contentsOfFile: url.path) {
                avatarView.image = image
                avatarView.contentMode = .scaleAspectFill
                return
            }
        }
        avatarView.image = UIImage(systemName: selectedSymbol ?? "person.crop.circle")
        avatarView.contentMode = .scaleAspectFit
    }

    private func pickPhoto() {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider, provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            guard let image = object as? UIImage, let data = Self.downscaledJPEG(image) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingAvatarData = data
                self.selectedSymbol = nil
                self.selectedImageFilename = nil
                self.avatarButton.menu = self.avatarMenu()
                self.refreshAvatar()
            }
        }
    }

    private static func downscaledJPEG(_ image: UIImage, maximumSide: CGFloat = 512) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maximumSide / max(size.width, size.height))
        let target = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return rendered.jpegData(compressionQuality: 0.85)
    }

    func textViewDidChange(_: UITextView) {
        refreshCounter()
    }

    private func refreshCounter() {
        personaCounter.text = "\(personaView.text.count) / \(CharacterStore.maximumPersonaCharacters) 个字符"
    }

    @objc private func cancelTapped() {
        navigationController?.popViewController(animated: true)
    }

    @objc private func saveTapped() {
        view.endEditing(true)
        let name = nameField.text ?? ""
        let model = modelField.text ?? ""
        var edited = card
        edited.name = name
        edited.persona = personaView.text ?? ""
        edited.model = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : model
        if pendingAvatarData == nil {
            edited.avatarSymbol = selectedSymbol
            edited.avatarImage = selectedImageFilename
        }
        do {
            let saved: CharacterCard
            if isNew {
                saved = try store.create(
                    name: edited.name,
                    persona: edited.persona,
                    model: edited.model,
                    avatarSymbol: edited.avatarSymbol,
                    avatarImage: edited.avatarImage,
                )
            } else {
                saved = try store.update(edited)
            }
            if let data = pendingAvatarData {
                _ = try store.saveAvatarImage(id: saved.id, data: data, fileExtension: "jpg")
            }
            NotificationCenter.default.post(name: .charactersDidChange, object: nil)
            onSaved?()
            navigationController?.popViewController(animated: true)
        } catch {
            let alert = UIAlertController(title: "无法保存角色卡", message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            present(alert, animated: true)
        }
    }
}
