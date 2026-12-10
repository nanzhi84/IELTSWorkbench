import IELTSData
import SwiftUI

public enum ErrorTypeMenuBuilder {
    private typealias Entry = (raw: String, short: String, display: String, isLucky: Bool)

    private static func entries(for skill: Skill) -> (standard: [Entry], needsReview: Entry) {
        if skill == .reading {
            let nr = ReadingErrorType.needsReview
            return (
                ReadingErrorType.standardCases.map { ($0.rawValue, $0.shortName, $0.displayName, $0 == .guessedLucky) },
                (nr.rawValue, nr.shortName, nr.displayName, false)
            )
        }
        let nr = ListeningErrorType.needsReview
        return (
            ListeningErrorType.standardCases.map { ($0.rawValue, $0.shortName, $0.displayName, $0 == .guessedLucky) },
            (nr.rawValue, nr.shortName, nr.displayName, false)
        )
    }

    public static func shortLabel(skill: Skill, code: String) -> String {
        guard let trimmed = code.dsNonEmpty else { return "待归因" }
        return skill == .reading ? ReadingErrorType.shortName(for: trimmed) : ListeningErrorType.shortName(for: trimmed)
    }

    public static func isUnattributed(code: String) -> Bool {
        guard let trimmed = code.dsNonEmpty else { return true }
        return trimmed == ReadingErrorType.needsReview.rawValue || trimmed == ListeningErrorType.needsReview.rawValue
    }

    private static func item(
        _ id: String, _ title: String, selected: Bool, value: String?, onSelect: @escaping (String?) -> Void
    ) -> DesktopMenuNode {
        .item(id: id, title: title, isSelected: selected) { onSelect(value) }
    }

    private static func coreGroups(
        skill: Skill, current: String?, includeGuessedLucky: Bool = true, useShortTitles: Bool = true,
        stdId: String, nrId: String, onSelect: @escaping (String?) -> Void
    ) -> [DesktopMenuNode] {
        let (std, nr) = entries(for: skill)
        return [
            .group(id: stdId, items: std.filter { includeGuessedLucky || !$0.isLucky }.map {
                item("err-\($0.raw)", useShortTitles ? $0.short : $0.display, selected: current == $0.raw, value: $0.raw, onSelect: onSelect)
            }),
            .group(id: nrId, items: [
                item("err-needs-review", useShortTitles ? nr.short : nr.display, selected: current == nr.raw, value: nr.raw, onSelect: onSelect),
            ]),
        ]
    }

    public static func pickerNodes(
        skill: Skill, current: String, includeGuessedLucky: Bool = true, includeClear: Bool = true,
        useShortTitles: Bool = false, onSelect: @escaping (String?) -> Void
    ) -> [DesktopMenuNode] {
        var groups = coreGroups(
            skill: skill, current: current, includeGuessedLucky: includeGuessedLucky, useShortTitles: useShortTitles,
            stdId: "standard", nrId: "needs-review", onSelect: onSelect
        )
        if includeClear {
            groups.append(.group(id: "clear", items: [item("err-clear", "清除归因", selected: false, value: nil, onSelect: onSelect)]))
        }
        return groups
    }

    public static func filterNodes(skill: Skill, current: String?, onSelect: @escaping (String?) -> Void) -> [DesktopMenuNode] {
        let allSel = current == nil || current?.isEmpty == true
        return [.group(id: "err-all-group", items: [item("err-all", "全部错因", selected: allSel, value: nil, onSelect: onSelect)])]
            + coreGroups(skill: skill, current: current, stdId: "err-standard-group", nrId: "err-needs-review-group", onSelect: onSelect)
    }
}
