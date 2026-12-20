import ApelinCore
import UIKit

/// 编辑工作流的定时触发：开启/关闭、每天或间隔、时区。
/// 保存后把新的 `WorkflowSchedule?` 交回工作流编辑页；nil 表示关闭定时。
final class WorkflowScheduleEditorController: UIViewController, UITextFieldDelegate {
    private static let commonZones: [(id: String?, title: String)] = [
        (nil, "设备时区（跟随系统）"),
        ("Asia/Shanghai", "Asia/Shanghai · 中国标准时间"),
        ("Asia/Hong_Kong", "Asia/Hong_Kong"),
        ("Asia/Taipei", "Asia/Taipei"),
        ("Asia/Tokyo", "Asia/Tokyo"),
        ("Asia/Singapore", "Asia/Singapore"),
        ("Europe/London", "Europe/London"),
        ("Europe/Berlin", "Europe/Berlin"),
        ("America/New_York", "America/New_York"),
        ("America/Los_Angeles", "America/Los_Angeles"),
        ("UTC", "UTC"),
    ]

    private let original: WorkflowSchedule?
    private let onSave: (WorkflowSchedule?) -> Void

    private let enabledSwitch = UISwitch()
    private let kindControl = UISegmentedControl(items: ["每天", "间隔"])
    private let timePicker = UIDatePicker()
    private let minutesField = UITextField()
    private let timeZoneButton = UIButton(type: .system)
    private let dailyStack = UIStackView()
    private let intervalStack = UIStackView()
    private var timeZoneID: String?

    init(schedule: WorkflowSchedule?, onSave: @escaping (WorkflowSchedule?) -> Void) {
        original = schedule
        self.onSave = onSave
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(schedule:onSave:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "定时触发"
        view.backgroundColor = .systemGroupedBackground
        let done = UIBarButtonItem(title: "完成", primaryAction: UIAction { [weak self] _ in self?.save() })
        done.style = .done
        navigationItem.rightBarButtonItem = done

        let scrollView = UIScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.keyboardDismissMode = .interactive
        view.addSubview(scrollView)
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -20),
        ])

        // 开启/关闭
        let enableRow = UIStackView()
        enableRow.axis = .horizontal
        enableRow.alignment = .center
        enableRow.spacing = 8
        let enableLabel = UILabel()
        enableLabel.text = "开启定时触发"
        enableLabel.font = .preferredFont(forTextStyle: .body)
        enableLabel.adjustsFontForContentSizeCategory = true
        enableLabel.numberOfLines = 0
        enabledSwitch.isOn = original?.isEnabled ?? false
        enabledSwitch.accessibilityLabel = "开启定时触发"
        enabledSwitch.addAction(UIAction { [weak self] _ in self?.updateVisibility() }, for: .valueChanged)
        enableRow.addArrangedSubview(enableLabel)
        enableRow.addArrangedSubview(enabledSwitch)
        stack.addArrangedSubview(enableRow)

        // 触发方式
        stack.addArrangedSubview(makeLabel("触发方式"))
        if let kind = original?.kind, let index = [WorkflowSchedule.Kind.daily, .interval].firstIndex(of: kind) {
            kindControl.selectedSegmentIndex = index
        } else {
            kindControl.selectedSegmentIndex = 0
        }
        kindControl.accessibilityLabel = "触发方式"
        kindControl.addAction(UIAction { [weak self] _ in self?.updateVisibility() }, for: .valueChanged)
        stack.addArrangedSubview(kindControl)

        // 每天时间
        dailyStack.axis = .vertical
        dailyStack.spacing = 8
        dailyStack.addArrangedSubview(makeLabel("每天触发时间（24 小时制）"))
        timePicker.datePickerMode = .time
        timePicker.preferredDatePickerStyle = .wheels
        timePicker.locale = Locale(identifier: "zh_CN")
        timePicker.minuteInterval = 1
        timePicker.accessibilityLabel = "每天触发时间"
        timePicker.date = initialDate()
        dailyStack.addArrangedSubview(timePicker)
        stack.addArrangedSubview(dailyStack)

        // 间隔分钟
        intervalStack.axis = .vertical
        intervalStack.spacing = 8
        intervalStack.addArrangedSubview(makeLabel("间隔分钟数"))
        minutesField.text = original?.intervalMinutes.map(String.init) ?? "30"
        minutesField.placeholder = "例如 30"
        minutesField.keyboardType = .numberPad
        minutesField.borderStyle = .roundedRect
        minutesField.clearButtonMode = .whileEditing
        minutesField.accessibilityLabel = "间隔分钟数"
        minutesField.delegate = self
        intervalStack.addArrangedSubview(minutesField)
        let intervalHint = makeHint("1 到 \(WorkflowSchedule.maximumIntervalMinutes) 分钟（7 天）。按实际经过的分钟数计算，不受时区与夏令时影响。")
        intervalStack.addArrangedSubview(intervalHint)
        stack.addArrangedSubview(intervalStack)

        // 时区
        stack.addArrangedSubview(makeLabel("时区"))
        timeZoneID = original?.timeZoneID
        timeZoneButton.contentHorizontalAlignment = .leading
        timeZoneButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        timeZoneButton.titleLabel?.adjustsFontForContentSizeCategory = true
        timeZoneButton.titleLabel?.numberOfLines = 0
        timeZoneButton.setTitle(currentTimeZoneTitle(), for: .normal)
        timeZoneButton.accessibilityLabel = "触发时区"
        timeZoneButton.addAction(UIAction { [weak self] _ in self?.chooseTimeZone() }, for: .touchUpInside)
        stack.addArrangedSubview(timeZoneButton)

        stack.addArrangedSubview(makeHint(
            "每天按所选时区的本地时间触发；夏令时跳过的本地时间顺延到跳变后的同一分钟（例如 02:30 变成 03:30），重复的本地时间只在第一次触发。选「设备时区」时，每次计算都跟随设备当前时区。\n定时触发与手动运行使用相同的权限模式和工具权限策略；需要审批的操作仍会停下来等你批准。"
        ))

        updateVisibility()
    }

    private func initialDate() -> Date {
        let hour = original?.hour ?? 9
        let minute = original?.minute ?? 0
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var components = DateComponents()
        components.year = 2001
        components.month = 1
        components.day = 1
        components.hour = hour
        components.minute = minute
        return calendar.date(from: components) ?? Date()
    }

    private func makeLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        return label
    }

    private func makeHint(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        return label
    }

    private func updateVisibility() {
        let enabled = enabledSwitch.isOn
        kindControl.isEnabled = enabled
        timePicker.isEnabled = enabled
        minutesField.isEnabled = enabled
        timeZoneButton.isEnabled = enabled
        let daily = kindControl.selectedSegmentIndex == 0
        dailyStack.isHidden = !daily
        intervalStack.isHidden = daily
        dailyStack.alpha = enabled ? 1 : 0.5
        intervalStack.alpha = enabled ? 1 : 0.5
        timeZoneButton.alpha = enabled ? 1 : 0.5
    }

    private func currentTimeZoneTitle() -> String {
        let id = (timeZoneID?.isEmpty == false) ? timeZoneID : nil
        if let entry = Self.commonZones.first(where: { $0.id == id }) {
            return entry.title
        }
        if let id, let zone = TimeZone(identifier: id) {
            return "\(id) · \(zone.localizedName(for: .standard, locale: Locale(identifier: "zh_CN")) ?? id)"
        }
        return "设备时区（跟随系统）"
    }

    private func chooseTimeZone() {
        let sheet = UIAlertController(title: "触发时区", message: "每天触发按这个时区的本地时间计算。", preferredStyle: .actionSheet)
        for entry in Self.commonZones {
            sheet.addAction(UIAlertAction(title: entry.title, style: .default) { [weak self] _ in
                self?.timeZoneID = entry.id
                self?.timeZoneButton.setTitle(self?.currentTimeZoneTitle(), for: .normal)
            })
        }
        sheet.addAction(UIAlertAction(title: "自定义时区标识符…", style: .default) { [weak self] _ in
            self?.promptCustomTimeZone()
        })
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = timeZoneButton
            popover.sourceRect = timeZoneButton.bounds
        }
        present(sheet, animated: true)
    }

    private func promptCustomTimeZone() {
        let alert = UIAlertController(
            title: "自定义时区标识符",
            message: "填写 IANA 时区标识，例如 Asia/Shanghai 或 America/New_York。",
            preferredStyle: .alert,
        )
        alert.addTextField { [weak self] field in
            field.text = self?.timeZoneID
            field.placeholder = "Asia/Shanghai"
            field.accessibilityLabel = "时区标识符"
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let text = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                self.timeZoneID = nil
            } else if TimeZone(identifier: text) == nil {
                self.presentMessage("时区无效", "没有找到时区「\(text)」。请填写类似 Asia/Shanghai 的 IANA 标识。")
                return
            } else {
                self.timeZoneID = text
            }
            self.timeZoneButton.setTitle(self.currentTimeZoneTitle(), for: .normal)
        })
        present(alert, animated: true)
    }

    private func presentMessage(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        present(alert, animated: true)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    private func save() {
        view.endEditing(true)
        guard enabledSwitch.isOn else {
            onSave(nil)
            navigationController?.popViewController(animated: true)
            return
        }
        let schedule: WorkflowSchedule
        if kindControl.selectedSegmentIndex == 0 {
            let components = Calendar.current.dateComponents([.hour, .minute], from: timePicker.date)
            schedule = WorkflowSchedule(
                kind: .daily,
                hour: components.hour ?? 9,
                minute: components.minute ?? 0,
                timeZoneID: timeZoneID,
                isEnabled: true,
            )
        } else {
            let text = (minutesField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let minutes = Int(text) else {
                presentMessage("间隔无效", "请填写整数分钟数，例如 30。")
                return
            }
            schedule = WorkflowSchedule(
                kind: .interval,
                intervalMinutes: minutes,
                timeZoneID: timeZoneID,
                isEnabled: true,
            )
        }
        if let error = schedule.validationError() {
            presentMessage("无法保存定时", error)
            return
        }
        onSave(schedule)
        navigationController?.popViewController(animated: true)
    }
}
