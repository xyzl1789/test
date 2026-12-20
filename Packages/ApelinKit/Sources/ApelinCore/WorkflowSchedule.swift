import Foundation

/// 工作流的定时触发规则。
///
/// 时区规则：
/// - `timeZoneID` 为空（nil）时跟随设备当前时区，每次计算下一次触发都用当时的设备时区；
/// - `timeZoneID` 非空时必须是有效的 IANA 时区标识（如 `Asia/Shanghai`），按该时区的
///   本地时钟计算，不受设备时区变化影响。
///
/// 夏令时规则（每天触发）：
/// - 跳过的本地时间（春季拨快）顺延到跳变后的同一分钟（例如 02:30 变成 03:30）；
/// - 重复的本地时间（秋季拨慢）只在第一次出现时触发一次。
/// - 间隔触发按实际经过的分钟数计算，不受时区与夏令时影响。
public struct WorkflowSchedule: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case daily
        case interval
    }

    /// 间隔触发允许的分钟数上限：7 天。
    public static let maximumIntervalMinutes = 7 * 24 * 60

    public var kind: Kind
    /// 每天触发的本地小时（0–23），仅 `daily` 使用。
    public var hour: Int?
    /// 每天触发的本地分钟（0–59），仅 `daily` 使用。
    public var minute: Int?
    /// 间隔触发的分钟数（1–`maximumIntervalMinutes`），仅 `interval` 使用。
    public var intervalMinutes: Int?
    /// IANA 时区标识；nil 表示跟随设备当前时区。
    public var timeZoneID: String?
    /// 是否启用。暂停运行或取消运行时调度器会把它设为 false，编辑页可重新开启。
    public var isEnabled: Bool

    public init(
        kind: Kind,
        hour: Int? = nil,
        minute: Int? = nil,
        intervalMinutes: Int? = nil,
        timeZoneID: String? = nil,
        isEnabled: Bool = true,
    ) {
        self.kind = kind
        self.hour = hour
        self.minute = minute
        self.intervalMinutes = intervalMinutes
        self.timeZoneID = timeZoneID
        self.isEnabled = isEnabled
    }

    /// 配置是否有问题；nil 表示有效。
    public func validationError() -> String? {
        switch kind {
        case .daily:
            guard let hour, let minute, (0 ... 23).contains(hour), (0 ... 59).contains(minute) else {
                return "每天触发的时间无效，小时应在 0–23、分钟应在 0–59。"
            }
        case .interval:
            guard let intervalMinutes, intervalMinutes >= 1, intervalMinutes <= Self.maximumIntervalMinutes else {
                return "间隔分钟数必须在 1 到 \(Self.maximumIntervalMinutes) 之间。"
            }
        }
        if let timeZoneID, !timeZoneID.isEmpty, TimeZone(identifier: timeZoneID) == nil {
            return "时区标识「\(timeZoneID)」无效。"
        }
        return nil
    }

    /// 实际用于计算的时区：固定时区，或传入的设备时区。
    public func resolvedTimeZone(device: TimeZone = .current) -> TimeZone {
        if let timeZoneID, !timeZoneID.isEmpty, let fixed = TimeZone(identifier: timeZoneID) {
            return fixed
        }
        return device
    }
}

/// 每个工作流的调度游标。由会话宿主写、主应用读，用来在进程重启后从原来的
/// 计划时间继续，而不是重新从启用时刻开始。
public struct WorkflowScheduleState: Codable, Sendable, Equatable {
    public var workflowID: UUID
    /// 这份状态对应的定时配置；配置被编辑后与定义不一致，调度器会重新起算。
    public var schedule: WorkflowSchedule
    public var nextFireAt: Date?
    public var updatedAt: Date
    public var lastRunID: UUID?
    public var lastTriggeredAt: Date?

    public init(
        workflowID: UUID,
        schedule: WorkflowSchedule,
        nextFireAt: Date?,
        updatedAt: Date = Date(),
        lastRunID: UUID? = nil,
        lastTriggeredAt: Date? = nil,
    ) {
        self.workflowID = workflowID
        self.schedule = schedule
        self.nextFireAt = nextFireAt
        self.updatedAt = updatedAt
        self.lastRunID = lastRunID
        self.lastTriggeredAt = lastTriggeredAt
    }
}

/// 一次到期的评估结果：只补最近一个到期时间点，更早的错过合并计数。
public struct WorkflowScheduleEvaluation: Equatable, Sendable {
    /// 最近一个不晚于 `now` 的计划时间；没有到期时为 nil。
    public var due: Date?
    /// 早于 `due` 的错过次数（这些不再单独补跑，合并进本次运行记录）。
    public var missedBeforeDue: Int
    /// `now` 之后的下一次计划时间。
    public var nextFireAt: Date?
    /// 错过次数超过统计上限时为 true。
    public var truncated: Bool

    public init(due: Date? = nil, missedBeforeDue: Int = 0, nextFireAt: Date? = nil, truncated: Bool = false) {
        self.due = due
        self.missedBeforeDue = missedBeforeDue
        self.nextFireAt = nextFireAt
        self.truncated = truncated
    }
}

/// 纯时间计算：不读文件、不看系统状态，所有结果只取决于传入的时间与规则。
public enum WorkflowScheduleCalculator {
    /// 一次最多统计多少个错过的时间点；超过后只标记 truncated，不会无限循环补跑。
    public static let maximumMissedOccurrences = 1000

    // MARK: 下一次触发

    public static func nextFireDate(
        after reference: Date,
        schedule: WorkflowSchedule,
        deviceTimeZone: TimeZone = .current,
    ) -> Date? {
        guard schedule.isEnabled else { return nil }
        let timeZone = schedule.resolvedTimeZone(device: deviceTimeZone)
        switch schedule.kind {
        case .interval:
            guard let minutes = schedule.intervalMinutes, minutes >= 1 else { return nil }
            return reference.addingTimeInterval(Double(minutes) * 60)
        case .daily:
            guard let hour = schedule.hour, let minute = schedule.minute,
                  (0 ... 23).contains(hour), (0 ... 59).contains(minute)
            else { return nil }
            var day = localDay(of: reference, in: timeZone)
            for _ in 0 ..< 800 {
                guard let candidate = occurrence(
                    day: day,
                    hour: hour,
                    minute: minute,
                    in: timeZone,
                ) else { return nil }
                if candidate > reference { return candidate }
                day = addingOneDay(to: day)
            }
            return nil
        }
    }

    /// 不晚于 `now` 的最近一个计划时间。
    public static func latestOccurrence(
        onOrBefore now: Date,
        schedule: WorkflowSchedule,
        deviceTimeZone: TimeZone = .current,
    ) -> Date? {
        guard schedule.isEnabled else { return nil }
        let timeZone = schedule.resolvedTimeZone(device: deviceTimeZone)
        switch schedule.kind {
        case .interval:
            guard let minutes = schedule.intervalMinutes, minutes >= 1 else { return nil }
            return now
        case .daily:
            guard let hour = schedule.hour, let minute = schedule.minute,
                  (0 ... 23).contains(hour), (0 ... 59).contains(minute)
            else { return nil }
            var day = localDay(of: now, in: timeZone)
            for _ in 0 ..< 800 {
                guard let candidate = occurrence(
                    day: day,
                    hour: hour,
                    minute: minute,
                    in: timeZone,
                ) else { return nil }
                if candidate <= now { return candidate }
                day = addingOneDay(to: day, value: -1)
            }
            return nil
        }
    }

    // MARK: 到期评估

    /// 从已持久化的 `nextFireAt` 开始评估：到期时只返回最近一个到期时间点，
    /// 更早的错过次数放进 `missedBeforeDue`；`nextFireAt` 已经晚于 `now` 时没有到期。
    public static func evaluate(
        schedule: WorkflowSchedule,
        nextFireAt: Date,
        now: Date,
        deviceTimeZone: TimeZone = .current,
        maximumMissed: Int = maximumMissedOccurrences,
    ) -> WorkflowScheduleEvaluation {
        guard schedule.isEnabled else { return WorkflowScheduleEvaluation() }
        let timeZone = schedule.resolvedTimeZone(device: deviceTimeZone)
        let limit = max(0, maximumMissed)
        guard nextFireAt <= now else {
            return WorkflowScheduleEvaluation(due: nil, missedBeforeDue: 0, nextFireAt: nextFireAt, truncated: false)
        }
        switch schedule.kind {
        case .interval:
            guard let minutes = schedule.intervalMinutes, minutes >= 1 else {
                return WorkflowScheduleEvaluation()
            }
            let step = Double(minutes) * 60
            let elapsed = now.timeIntervalSince(nextFireAt)
            let occurrences = max(1, Int(floor(elapsed / step)) + 1)
            let due = nextFireAt.addingTimeInterval(Double(occurrences - 1) * step)
            let after = due.addingTimeInterval(step)
            let missed = occurrences - 1
            return WorkflowScheduleEvaluation(
                due: due,
                missedBeforeDue: min(missed, limit),
                nextFireAt: after,
                truncated: missed > limit,
            )
        case .daily:
            guard let due = latestOccurrence(onOrBefore: now, schedule: schedule, deviceTimeZone: timeZone),
                  due >= nextFireAt
            else {
                return WorkflowScheduleEvaluation()
            }
            var missed = 0
            var truncated = false
            var cursor = nextFireAt
            while cursor < due {
                missed += 1
                if missed > limit {
                    missed = limit
                    truncated = true
                    break
                }
                guard let following = nextFireDate(after: cursor, schedule: schedule, deviceTimeZone: timeZone),
                      following > cursor
                else { break }
                cursor = following
            }
            let after = nextFireDate(after: now, schedule: schedule, deviceTimeZone: timeZone)
            return WorkflowScheduleEvaluation(
                due: due,
                missedBeforeDue: missed,
                nextFireAt: after,
                truncated: truncated,
            )
        }
    }

    // MARK: 本地日历与夏令时

    private struct LocalDay: Equatable {
        var year: Int
        var month: Int
        var day: Int
    }

    private static func localDay(of date: Date, in timeZone: TimeZone) -> LocalDay {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return LocalDay(
            year: components.year ?? 1970,
            month: components.month ?? 1,
            day: components.day ?? 1,
        )
    }

    private static func localComponents(of date: Date, in timeZone: TimeZone) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    }

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }()

    /// 把本地年月日时分当作 UTC 时刻，只用来做日期加减，不参与时区换算。
    private static func naiveDate(day: LocalDay, hour: Int, minute: Int) -> Date? {
        let components = DateComponents(
            year: day.year,
            month: day.month,
            day: day.day,
            hour: hour,
            minute: minute,
            second: 0,
        )
        return utcCalendar.date(from: components)
    }

    private static func addingOneDay(to day: LocalDay, value: Int = 1) -> LocalDay {
        guard let noon = naiveDate(day: day, hour: 12, minute: 0),
              let moved = utcCalendar.date(byAdding: .day, value: value, to: noon)
        else {
            return day
        }
        let components = utcCalendar.dateComponents([.year, .month, .day], from: moved)
        return LocalDay(
            year: components.year ?? day.year,
            month: components.month ?? day.month,
            day: components.day ?? day.day,
        )
    }

    /// 求某个本地日期 `hour:minute` 对应的绝对时刻。
    ///
    /// 先按目标日期前后一天采样时区偏移，得到可能的绝对时刻；本地时间存在时取
    /// 最早的一个（重复时间只在第一次触发），不存在（夏令时跳过）时取本地时间
    /// 不早于目标的最近时刻（同一分钟顺延，如 02:30 → 03:30）。
    private static func occurrence(
        day: LocalDay,
        hour: Int,
        minute: Int,
        in timeZone: TimeZone,
    ) -> Date? {
        guard let naive = naiveDate(day: day, hour: hour, minute: minute) else { return nil }
        let naiveSeconds = naive.timeIntervalSince1970
        var offsets = Set<Int>()
        for delta in [-86_400.0, 0.0, 86_400.0] {
            offsets.insert(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: naiveSeconds + delta)))
        }
        // 极端时区可能在目标日附近有两次偏移变化；前后两天各再采样一次更稳。
        for delta in [-172_800.0, 172_800.0] {
            offsets.insert(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: naiveSeconds + delta)))
        }
        let target = hour * 60 + minute
        var exact: [Date] = []
        var notBefore: [Date] = []
        for offset in offsets {
            let candidate = Date(timeIntervalSince1970: naiveSeconds - Double(offset))
            let parts = localComponents(of: candidate, in: timeZone)
            guard parts.year == day.year, parts.month == day.month, parts.day == day.day,
                  let localHour = parts.hour, let localMinute = parts.minute
            else { continue }
            let total = localHour * 60 + localMinute
            if total == target, parts.second == 0 {
                exact.append(candidate)
            }
            if total >= target {
                notBefore.append(candidate)
            }
        }
        if let earliest = exact.min() { return earliest }
        return notBefore.min()
    }
}

/// 调度器的一次决策结果（纯逻辑，便于单元测试）。
public struct WorkflowSchedulePlan: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        /// 没到时间，或者没有启用定时。
        case none
        /// 第一次看到这份定时配置（或配置刚改变）：只记下下次时间，不补跑。
        case arm
        /// 到期且可以运行。
        case trigger
        /// 这个工作流已有未结束的运行，本次跳过并记录。
        case skipExistingRun
        /// 缺少必填输入变量，本次跳过并记录。
        case skipMissingInput(String)
    }

    public var action: Action
    public var scheduledFor: Date?
    public var missedOccurrences: Int
    public var truncated: Bool
    public var nextFireAt: Date?
    public var triggerNote: String?

    public init(
        action: Action,
        scheduledFor: Date? = nil,
        missedOccurrences: Int = 0,
        truncated: Bool = false,
        nextFireAt: Date? = nil,
        triggerNote: String? = nil,
    ) {
        self.action = action
        self.scheduledFor = scheduledFor
        self.missedOccurrences = missedOccurrences
        self.truncated = truncated
        self.nextFireAt = nextFireAt
        self.triggerNote = triggerNote
    }
}

/// 把定时的状态、到期评估与工作流现状合成一次决策。
public enum WorkflowSchedulePlanner {
    /// 错过的多个时间点合并成最近一次：只补一次，其余记在运行记录的
    /// `coalescedOccurrences` 与说明里，不会无限补跑。
    public static func plan(
        definition: WorkflowDefinition,
        state: WorkflowScheduleState?,
        now: Date,
        deviceTimeZone: TimeZone = .current,
        hasUnfinishedRun: Bool,
        maximumMissed: Int = WorkflowScheduleCalculator.maximumMissedOccurrences,
    ) -> WorkflowSchedulePlan {
        guard let schedule = definition.schedule, schedule.isEnabled else {
            return WorkflowSchedulePlan(action: .none)
        }
        let next = WorkflowScheduleCalculator.nextFireDate(
            after: now,
            schedule: schedule,
            deviceTimeZone: deviceTimeZone,
        )
        guard let state, state.schedule == schedule, let armed = state.nextFireAt else {
            return WorkflowSchedulePlan(action: .arm, nextFireAt: next)
        }
        let evaluation = WorkflowScheduleCalculator.evaluate(
            schedule: schedule,
            nextFireAt: armed,
            now: now,
            deviceTimeZone: deviceTimeZone,
            maximumMissed: maximumMissed,
        )
        guard let due = evaluation.due else {
            return WorkflowSchedulePlan(
                action: .none,
                missedOccurrences: 0,
                truncated: false,
                nextFireAt: evaluation.nextFireAt ?? next,
            )
        }
        let missedNote: String? = evaluation.missedBeforeDue > 0
            ? "错过 \(evaluation.missedBeforeDue) 个计划时间，已合并为最近一次"
                + (evaluation.truncated ? "（超过统计上限）" : "")
            : nil
        if hasUnfinishedRun {
            let note = ["已有未结束的运行，跳过本次定时触发", missedNote].compactMap(\.self).joined(separator: "；")
            return WorkflowSchedulePlan(
                action: .skipExistingRun,
                scheduledFor: due,
                missedOccurrences: evaluation.missedBeforeDue,
                truncated: evaluation.truncated,
                nextFireAt: evaluation.nextFireAt,
                triggerNote: note,
            )
        }
        if let input = definition.inputs.first(where: {
            $0.isRequired && $0.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            let note = ["缺少必填变量「\(input.displayTitle)」，跳过本次定时触发", missedNote]
                .compactMap(\.self).joined(separator: "；")
            return WorkflowSchedulePlan(
                action: .skipMissingInput(input.displayTitle),
                scheduledFor: due,
                missedOccurrences: evaluation.missedBeforeDue,
                truncated: evaluation.truncated,
                nextFireAt: evaluation.nextFireAt,
                triggerNote: note,
            )
        }
        return WorkflowSchedulePlan(
            action: .trigger,
            scheduledFor: due,
            missedOccurrences: evaluation.missedBeforeDue,
            truncated: evaluation.truncated,
            nextFireAt: evaluation.nextFireAt,
            triggerNote: missedNote,
        )
    }
}
