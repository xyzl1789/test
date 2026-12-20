import ApelinCore
import UIKit

/// 聊天页的会话角色设置：指定默认角色，或勾选多个参与协作的角色。
/// 检查点名的 @角色 优先于这里勾选的参与者，参与者优先于默认角色。
final class CharacterChatPickerController: UITableViewController {
    private let store = CharacterStore(root: DataFolder.app.root)
    private var cards: [CharacterCard] = []
    private var binding: CharacterChatBinding
    private let onChange: (CharacterChatBinding) -> Void

    init(binding: CharacterChatBinding, onChange: @escaping (CharacterChatBinding) -> Void) {
        self.binding = binding
        self.onChange = onChange
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(binding:onChange:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "会话角色"
        navigationItem.backButtonDisplayMode = .minimal
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 56
        NotificationCenter.default.addObserver(self, selector: #selector(loadCards), name: .charactersDidChange, object: nil)
        loadCards()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loadCards()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        onChange(binding)
    }

    @objc private func loadCards() {
        cards = (try? store.list()) ?? []
        if cards.isEmpty {
            tableView.backgroundView = EmptyStateView(
                symbolName: "person.2.circle",
                title: "还没有角色卡",
                text: "先到 设置 ▸ Agent ▸ 角色卡 新建角色卡，再回到这里指定默认角色或选择多个角色一起参与。",
            )
        } else {
            tableView.backgroundView = nil
        }
        tableView.reloadData()
    }

    private var participants: [String] {
        binding.participantIDs ?? []
    }

    override func numberOfSections(in _: UITableView) -> Int { cards.isEmpty ? 0 : 2 }

    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        if cards.isEmpty { return 0 }
        return section == 0 ? cards.count + 1 : cards.count
    }

    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? "默认角色" : "多角色参与"
    }

    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        if cards.isEmpty { return nil }
        if section == 0 {
            return "没有在正文里 @ 点名时，由默认角色发言。选择「不使用角色」则保持原来的无角色对话。"
        }
        return "勾选多个角色后，一条消息会依次交给每个角色发言（各角色使用自己的人设与可选绑定模型），也可以用 @角色名 单独点名。角色不会改变审批模式与工具权限。"
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "row")
        var content = UIListContentConfiguration.subtitleCell()
        if indexPath.section == 0, indexPath.row == 0 {
            content.text = "不使用角色"
            content.secondaryText = "保持原有对话行为"
            content.secondaryTextProperties.color = .secondaryLabel
            content.image = UIImage(systemName: "nosign")
            content.imageProperties.tintColor = .secondaryLabel
            cell.accessoryType = binding.defaultCharacterID == nil ? .checkmark : .none
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = "不使用角色"
            cell.accessibilityValue = binding.defaultCharacterID == nil ? "已选择" : nil
            cell.accessibilityTraits = [.button]
        } else {
            let card = cards[indexPath.row - (indexPath.section == 0 ? 1 : 0)]
            content.text = card.name
            var detail: [String] = []
            if let model = card.model, !model.isEmpty { detail.append("模型：\(model)") }
            if indexPath.section == 1 {
                detail.append(participants.contains(card.id) ? "已参与" : "未参与")
                cell.accessoryType = participants.contains(card.id) ? .checkmark : .none
            } else {
                cell.accessoryType = binding.defaultCharacterID == card.id ? .checkmark : .none
            }
            content.secondaryText = detail.joined(separator: " · ")
            content.secondaryTextProperties.color = .secondaryLabel
            content.image = CharacterAvatar.image(for: card, pointSize: 20)
            content.imageProperties.maximumSize = CGSize(width: 32, height: 32)
            content.imageProperties.reservedLayoutSize = CGSize(width: 36, height: 36)
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = card.name
            cell.accessibilityValue = content.secondaryText
            cell.accessibilityTraits = indexPath.section == 1 && participants.contains(card.id) ? [.button, .selected] : [.button]
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 0 {
            if indexPath.row == 0 {
                binding.defaultCharacterID = nil
            } else {
                let card = cards[indexPath.row - 1]
                binding.defaultCharacterID = binding.defaultCharacterID == card.id ? nil : card.id
            }
        } else {
            let card = cards[indexPath.row]
            var list = participants
            if let index = list.firstIndex(of: card.id) {
                list.remove(at: index)
            } else {
                list.append(card.id)
            }
            binding.participantIDs = list.isEmpty ? nil : list
        }
        onChange(binding)
        tableView.reloadData()
    }
}
