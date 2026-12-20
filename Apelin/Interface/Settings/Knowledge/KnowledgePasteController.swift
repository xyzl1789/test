import ApelinCore
import UIKit

/// 粘贴文本导入：填一个标题和正文，导入到指定空间。同一空间里同名的文本
/// 再次导入会更新原文档，内容相同则不重复。
final class KnowledgePasteController: TableController, UITextViewDelegate {
    private enum Row: Hashable {
        case title
        case body
    }

    private final class DataSource: UITableViewDiffableDataSource<Int, Row> {
        override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
            switch section {
            case 0: return "标题"
            case 1: return "正文"
            default: return nil
            }
        }

        override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
            guard section == 1 else { return nil }
            return "导入时按约 \(KnowledgeStore.maximumChunkCharacters) 字一块切分（尽量在行边界断开），并记下每块的行号。单篇上限 \(KnowledgeStore.formatBytes(KnowledgeStore.maximumDocumentBytes))。"
        }
    }

    private let store = KnowledgeStore(root: DataFolder.app.root)
    private let space: KnowledgeSpace
    private let titleField = UITextField()
    private let bodyField = UITextView()
    private let bodyPlaceholder = UILabel()
    private var dataSource: DataSource!
    private var importing = false
    private lazy var importItem = UIBarButtonItem(
        title: "导入",
        primaryAction: UIAction { [weak self] _ in self?.performImport() }
    )

    init(space: KnowledgeSpace) {
        self.space = space
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(space:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "粘贴文本导入"
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = importItem
        tableView.keyboardDismissMode = .interactive

        titleField.placeholder = "给这篇文档起个名字，例如 部署笔记"
        titleField.accessibilityLabel = "标题"
        titleField.font = .preferredFont(forTextStyle: .body)
        titleField.adjustsFontForContentSizeCategory = true
        titleField.clearButtonMode = .whileEditing
        titleField.returnKeyType = .done
        titleField.autocapitalizationType = .none
        titleField.addAction(UIAction { [weak self] _ in self?.updateImport() }, for: .editingChanged)

        bodyField.accessibilityLabel = "正文"
        bodyField.font = .preferredFont(forTextStyle: .body)
        bodyField.adjustsFontForContentSizeCategory = true
        bodyField.backgroundColor = .clear
        bodyField.isScrollEnabled = false
        bodyField.textContainerInset = .zero
        bodyField.textContainer.lineFragmentPadding = 0
        bodyField.delegate = self

        bodyPlaceholder.text = "在这里粘贴或输入要导入的文本，支持中文和英文。"
        bodyPlaceholder.font = .preferredFont(forTextStyle: .body)
        bodyPlaceholder.adjustsFontForContentSizeCategory = true
        bodyPlaceholder.textColor = .placeholderText
        bodyPlaceholder.numberOfLines = 0
        bodyPlaceholder.isAccessibilityElement = false
        bodyPlaceholder.isUserInteractionEnabled = false
        bodyPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        bodyField.addSubview(bodyPlaceholder)
        NSLayoutConstraint.activate([
            bodyPlaceholder.leadingAnchor.constraint(equalTo: bodyField.frameLayoutGuide.leadingAnchor),
            bodyPlaceholder.trailingAnchor.constraint(equalTo: bodyField.frameLayoutGuide.trailingAnchor),
            bodyPlaceholder.topAnchor.constraint(equalTo: bodyField.frameLayoutGuide.topAnchor),
        ])

        let titleCell = fieldCell(titleField, minimumHeight: nil)
        let bodyCell = fieldCell(bodyField, minimumHeight: 200)
        dataSource = DataSource(tableView: tableView) { _, _, row in
            switch row {
            case .title: return titleCell
            case .body: return bodyCell
            }
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Row>()
        snapshot.appendSections([0, 1])
        snapshot.appendItems([.title], toSection: 0)
        snapshot.appendItems([.body], toSection: 1)
        dataSource.applyFirst(snapshot, to: tableView)
        updateImport()
    }

    private func fieldCell(_ field: UIView, minimumHeight: CGFloat?) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.isAccessibilityElement = false
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(field)
        let margins = cell.contentView.layoutMarginsGuide
        var constraints = [
            field.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            field.topAnchor.constraint(equalTo: margins.topAnchor),
            field.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
        ]
        if let minimumHeight {
            constraints.append(field.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumHeight))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }

    @objc dynamic func textViewDidChange(_: UITextView) {
        updateImport()
    }

    private func updateImport() {
        let title = (titleField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (bodyField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        importItem.isEnabled = !importing && !title.isEmpty && !body.isEmpty
        bodyPlaceholder.isHidden = !(bodyField.text ?? "").isEmpty
        bodyField.accessibilityHint = bodyPlaceholder.isHidden ? nil : bodyPlaceholder.text
    }

    private func performImport() {
        guard importItem.isEnabled, !importing else { return }
        let title = (titleField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = bodyField.text ?? ""
        importing = true
        updateImport()
        view.endEditing(true)
        let store = store
        let spaceID = space.id
        let spaceName = space.name
        Task { [weak self] in
            do {
                let result = try await Task.detached { try store.importText(body, title: title, spaceID: spaceID) }.value
                guard let self else { return }
                let document = result.document
                let heading: String
                switch result.change {
                case .created: heading = "已导入新文档"
                case .updated: heading = "已更新原有文档"
                case .unchanged: heading = "内容没有变化"
                }
                let tail = result.change == .unchanged ? "没有重复导入。" : ""
                presentKnowledgeNotice(
                    title: heading,
                    message: "《\(document.title)》在空间「\(spaceName)」里，共 \(document.chunkCount) 块、\(document.characterCount) 字。\(tail)"
                ) { [weak self] in
                    self?.navigationController?.popViewController(animated: true)
                }
            } catch {
                guard let self else { return }
                importing = false
                updateImport()
                presentKnowledgeNotice(title: "导入失败", message: error.localizedDescription)
            }
        }
    }
}
