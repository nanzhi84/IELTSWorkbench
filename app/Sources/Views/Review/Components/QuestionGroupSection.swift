import AppKit
import IELTSData
import SwiftUI

private struct CachedBlankLine: Sendable {
    let text: String
    let blankQNums: [Int]
    let validQuestionNumbers: Set<Int>
    let isStrong: Bool
    private let lazyAttr = ReviewLockedLazy<NSAttributedString>()

    func unselectedNSAttributed() -> NSAttributedString {
        lazyAttr.get {
            ReviewFormatting.nsInlineBlankAttributedString(
                lineText: text, validQuestionNumbers: validQuestionNumbers, selectedQNum: nil,
                baseFont: isStrong ? DS.Font.nsBodyStrong : DS.Font.nsBody, baseColor: DS.Color.nsInk
            )
        }
    }
}

private struct CachedNoteLine: Sendable {
    let line: NoteStemLine
    let blank: CachedBlankLine
}

private struct CachedQuestionSheetItem: Sendable {
    let stem: String
    let decodedOptions: [QuestionOption]
    let startsWithOwnBlank: Bool
    let blank: CachedBlankLine?
}

private struct CachedGroupSheetModel: Sendable {
    let cleanedRubric: String
    let tfngIntroLines: [String]?
    let tfngLegend: [ReviewFormatting.TFNGRubricParts.LegendRow]?
    let tfngLegendKeyWidth: CGFloat
    let standardRubricLines: [String]
    let noteLines: [CachedNoteLine]
    private let lazyTFNGIntro = ReviewLockedLazy<[NSAttributedString]>()
    private let lazyStandard = ReviewLockedLazy<[NSAttributedString]>()

    func tfngIntroNSAttributed() -> [NSAttributedString]? {
        tfngIntroLines.map { lines in lazyTFNGIntro.get { lines.map(ReviewFormatting.nsFormattedRubricAttributedString) } }
    }

    func standardRubricNSAttributed() -> [NSAttributedString] {
        standardRubricLines.isEmpty ? [] : lazyStandard.get { standardRubricLines.map(ReviewFormatting.nsFormattedRubricAttributedString) }
    }
}

private enum QuestionGroupSheetCache {
    private struct SheetKey: Hashable {
        let effectiveGroupType: String
        let validQuestionNumbers: [Int]
        let rawInstruction: String
        let trimmedSharedStem: String
        let fallbackQuestionText: String?
    }

    private struct ItemMetaKey: Hashable {
        let qId: Int64
        let qNum: Int
        let rawStem: String
        let optionsJson: String
        let validQuestionNumbers: [Int]
    }

    private static let sheetCache = ReviewBoundedCache<SheetKey, CachedGroupSheetModel>(countLimit: 48)
    private static let itemMetaCache = ReviewBoundedCache<ItemMetaKey, CachedQuestionSheetItem>(countLimit: 192)

    static func model(
        effectiveGroupType: String, rawInstruction: String, trimmedSharedStem: String,
        fallbackQuestionText: String?, validQuestionNumbers: Set<Int>
    ) -> CachedGroupSheetModel {
        let key = SheetKey(
            effectiveGroupType: effectiveGroupType, validQuestionNumbers: validQuestionNumbers.sorted(),
            rawInstruction: rawInstruction, trimmedSharedStem: trimmedSharedStem, fallbackQuestionText: fallbackQuestionText
        )
        return sheetCache.getOrInsert(key) {
            let cleaned = ReviewFormatting.cleanGroupRubric(rawInstruction, fallbackQuestionText: fallbackQuestionText)
            let tfng = (!cleaned.isEmpty && (effectiveGroupType == "tfng" || effectiveGroupType == "ynng"))
                ? ReviewFormatting.parseTFNGRubric(cleaned) : nil
            let maxW = tfng?.legend
                .map { ceil(($0.label as NSString).size(withAttributes: [.font: DS.Font.nsBodyStrong]).width) }
                .filter(\.isFinite).max() ?? 0
            let isNoteGroup = ["gap_fill", "summary_word_bank", "word_bank"].contains(effectiveGroupType)
            let noteLines: [CachedNoteLine] = (isNoteGroup && !trimmedSharedStem.isEmpty)
                ? LegacyReviewRecovery.formatStructuredNotesStem(trimmedSharedStem).map { line in
                    let nums = QuestionGroupSection.blankQuestionNumbers(in: line.text, validQuestionNumbers: validQuestionNumbers)
                    return CachedNoteLine(
                        line: line,
                        blank: CachedBlankLine(
                            text: line.text, blankQNums: nums, validQuestionNumbers: validQuestionNumbers, isStrong: line.kind == .heading
                        )
                    )
                }
                : []
            return CachedGroupSheetModel(
                cleanedRubric: cleaned, tfngIntroLines: tfng.map { ReviewFormatting.splitRubricParagraphs($0.intro) },
                tfngLegend: tfng?.legend,
                tfngLegendKeyWidth: tfng != nil ? min(96, max(DS.Space.optionKeyColumn, maxW)) : DS.Space.optionKeyColumn,
                standardRubricLines: (tfng == nil && !cleaned.isEmpty) ? ReviewFormatting.splitRubricParagraphs(cleaned) : [],
                noteLines: noteLines
            )
        }
    }

    static func itemMeta(
        for item: QuestionItem, resolvedRawStem: String, validQuestionNumbers: Set<Int>, sortedValidNums: [Int]
    ) -> CachedQuestionSheetItem {
        let key = ItemMetaKey(
            qId: item.id, qNum: item.qNum, rawStem: resolvedRawStem,
            optionsJson: item.optionsJson, validQuestionNumbers: sortedValidNums
        )
        return itemMetaCache.getOrInsert(key) {
            let stem = ReviewFormatting.stripTrailingBlankUnderscores(resolvedRawStem)
            let range = NSRange(stem.startIndex..., in: stem)
            let hasInlineBlank = QuestionGroupSection.matchesInlineBlank(in: stem, range: range)
            let blank = hasInlineBlank ? CachedBlankLine(
                text: stem,
                blankQNums: QuestionGroupSection.blankQuestionNumbers(in: stem, validQuestionNumbers: validQuestionNumbers),
                validQuestionNumbers: validQuestionNumbers, isStrong: false
            ) : nil
            return CachedQuestionSheetItem(
                stem: stem, decodedOptions: item.decodedOptions,
                startsWithOwnBlank: hasInlineBlank && QuestionGroupSection.startsWithOwnBlank(in: stem, range: range, qNum: item.qNum),
                blank: blank
            )
        }
    }
}

public struct QuestionGroupSection: View, Equatable {
    public let displayOrderIndex: Int
    public let partNumber: Int
    public let skill: Skill
    public var showPartPrefix = false
    public let group: QuestionGroup
    public let allGroupQuestions: [QuestionItem]
    public let visibleQuestions: [QuestionItem]
    public let recoveryBundle: RecoveredQuestionGroupBundle
    public var groupImagePaths: [String] = []
    public var predecodedAnchorsByQId: [Int64: EvidenceAnchor] = [:]
    public var selectedQuestionId: Int64? = nil
    public var isAudioReady = false
    public var focusCoordinator: ScrollReadingFocusCoordinator? = nil
    public var scrollSpaceName = "reviewQuestionsViewport"
    public var viewportHeight: CGFloat = 0
    public var contentWidth: CGFloat = 0
    public let paraphraseSourceHeader: String
    public var dataEpoch: UInt64? = nil
    public var clipContext: ReviewQuestionClipContext? = nil
    public var audioTimestampProvider: ((QuestionItem) -> Double?)? = nil
    public let onSelectQuestion: (QuestionItem) -> Void
    public let onSelectQuestionNumber: (Int) -> Void
    public let onToggleGuessed: (QuestionItem) -> Void
    public let onUpdateErrorType: (QuestionItem, String?) -> Void
    public var onPlayAudio: ((QuestionItem) -> Void)? = nil
    public var onTapParaphrase: ((QuestionItem, String) -> Void)? = nil
    public var onQuickClipParaphrase: ((QuestionItem, ParaphrasePair) -> Void)? = nil
    public let onPreviewImage: (NSImage, String) -> Void

    private static let leadingBlankRegex = try? NSRegularExpression(pattern: #"^\s*(\d{1,2})\s*_{2,}"#)

    public static func == (lhs: QuestionGroupSection, rhs: QuestionGroupSection) -> Bool {
        guard lhs.displayOrderIndex == rhs.displayOrderIndex, lhs.partNumber == rhs.partNumber, lhs.skill == rhs.skill,
              lhs.showPartPrefix == rhs.showPartPrefix, lhs.selectedQuestionId == rhs.selectedQuestionId,
              lhs.isAudioReady == rhs.isAudioReady, lhs.viewportHeight == rhs.viewportHeight, lhs.contentWidth == rhs.contentWidth,
              lhs.paraphraseSourceHeader == rhs.paraphraseSourceHeader,
              lhs.scrollSpaceName == rhs.scrollSpaceName, lhs.focusCoordinator === rhs.focusCoordinator,
              (lhs.onPlayAudio != nil) == (rhs.onPlayAudio != nil),
              (lhs.onTapParaphrase != nil) == (rhs.onTapParaphrase != nil),
              (lhs.onQuickClipParaphrase != nil) == (rhs.onQuickClipParaphrase != nil),
              lhs.groupImagePaths == rhs.groupImagePaths, lhs.group == rhs.group,
              lhs.allGroupQuestions == rhs.allGroupQuestions, lhs.visibleQuestions == rhs.visibleQuestions,
              ReviewClipEquality.equal(lhs.clipContext, rhs.clipContext)
        else { return false }

        if let lEpoch = lhs.dataEpoch, let rEpoch = rhs.dataEpoch { return lEpoch == rEpoch }
        return !lhs.allGroupQuestions.contains {
            lhs.recoveryBundle.cleanStemByQNum[$0.qNum] != rhs.recoveryBundle.cleanStemByQNum[$0.qNum]
                || lhs.recoveryBundle.optionsByQNum[$0.qNum] != rhs.recoveryBundle.optionsByQNum[$0.qNum]
        } && !lhs.visibleQuestions.contains {
            lhs.predecodedAnchorsByQId[$0.id] != rhs.predecodedAnchorsByQId[$0.id]
                || lhs.audioTimestampProvider?($0) != rhs.audioTimestampProvider?($0)
        }
    }

    private var trimmedSharedStem: String { group.sharedStem.trimmedReviewText }
    private var qStart: Int { group.qStart > 0 ? group.qStart : (allGroupQuestions.first?.qNum ?? 0) }
    private var qEnd: Int { group.qEnd > 0 ? group.qEnd : (allGroupQuestions.last?.qNum ?? qStart) }
    private var selectedQNumInGroup: Int? { selectedQuestionId.flatMap { id in allGroupQuestions.first { $0.id == id }?.qNum } }

    private var effectiveGroupType: String {
        let raw = group.questionType.trimmedReviewText.lowercased()
        if raw == "multi_mcq" || raw == "multiple_selection" {
            let lower = group.instruction.lowercased()
            let explicitlyMulti = ["choose two", "choose three", "which two", "which three"].contains(where: lower.contains)
            if !explicitlyMulti && trimmedSharedStem.isEmpty && group.options.isEmpty,
               Set(allGroupQuestions.map(resolvedQuestionStem).filter { !$0.isEmpty }).count >= 2 { return "mcq" }
        }
        return raw
    }

    private var questionsRangeTitle: String {
        guard qStart > 0 else { return "Group \(displayOrderIndex + 1)" }
        let base = qStart == qEnd ? "Question \(qStart)" : "Questions \(qStart)–\(qEnd)"
        return showPartPrefix ? "Part \(partNumber) \(base)" : base
    }

    private func multiMCQOptions(validNums: Set<Int>, sortedValidNums: [Int]) -> [QuestionOption] {
        if !group.options.isEmpty { return group.options }
        for item in allGroupQuestions {
            if let recovered = recoveryBundle.optionsByQNum[item.qNum], !recovered.isEmpty { return recovered }
            let meta = QuestionGroupSheetCache.itemMeta(
                for: item, resolvedRawStem: resolvedQuestionStem(for: item),
                validQuestionNumbers: validNums, sortedValidNums: sortedValidNums
            )
            if !meta.decodedOptions.isEmpty { return meta.decodedOptions }
        }
        return []
    }

    public var body: some View {
        let groupType = effectiveGroupType
        let validNums = Set(allGroupQuestions.map(\.qNum))
        let sortedValidNums = validNums.sorted()
        let sheetModel = QuestionGroupSheetCache.model(
            effectiveGroupType: groupType, rawInstruction: group.instruction, trimmedSharedStem: trimmedSharedStem,
            fallbackQuestionText: allGroupQuestions.first?.questionText, validQuestionNumbers: validNums
        )
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(questionsRangeTitle)
                    .font(DS.Font.titleTabular).foregroundStyle(DS.Color.ink)
                    .lineLimit(1).truncationMode(.tail).reviewLeadingFill()
                rubricSection(sheetModel: sheetModel)
                groupDiagramImagesSection
                questionSheetContent(groupType: groupType, validNums: validNums, sortedValidNums: sortedValidNums, sheetModel: sheetModel)
            }
            .reviewLeadingFill()
            if !visibleQuestions.isEmpty { answerBreakdownSection.padding(.top, DS.Space.s6) }
        }
        .reviewLeadingFill()
    }

    @ViewBuilder
    private var groupDiagramImagesSection: some View {
        var seen = Set<String>()
        let uniquePaths = groupImagePaths.filter { seen.insert($0).inserted }
        if !uniquePaths.isEmpty {
            VStack(alignment: .leading, spacing: DS.Space.s3) {
                ForEach(Array(uniquePaths.enumerated()), id: \.element) { idx, path in
                    let title = uniquePaths.count > 1 ? "\(questionsRangeTitle) 图 \(idx + 1)" : questionsRangeTitle
                    ReviewImageTile(resolvedPath: path, title: title, maxImageHeight: 280, skeletonHeight: 200, helpText: "放大查看") {
                        onPreviewImage($0, title)
                    }
                    .id(path)
                }
            }
            .padding(.top, DS.Space.s4)
            .reviewLeadingFill()
        }
    }

    @ViewBuilder
    private func rubricSection(sheetModel: CachedGroupSheetModel) -> some View {
        if !sheetModel.cleanedRubric.isEmpty {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                if sheetModel.tfngIntroLines != nil, let legend = sheetModel.tfngLegend {
                    if let intros = sheetModel.tfngIntroNSAttributed() { rubricParagraphs(intros, prefix: "tfng-intro") }
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        ForEach(Array(legend.enumerated()), id: \.offset) { _, row in
                            HStack(alignment: .top, spacing: DS.Space.s3) {
                                Text(row.label)
                                    .font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink).lineLimit(1)
                                    .frame(width: sheetModel.tfngLegendKeyWidth, alignment: .leading)
                                    .fixedSize(horizontal: true, vertical: false)
                                ClippableText(row.description, tone: .secondary, menuTitle: "题组说明", clip: clipContext)
                            }
                            .reviewLeadingFill()
                        }
                    }
                    .reviewLeadingFill()
                    .padding(.top, DS.Space.s1)
                } else {
                    rubricParagraphs(sheetModel.standardRubricNSAttributed(), prefix: "rubric")
                }
            }
                .reviewLeadingFill().padding(.top, DS.Space.s2)
        }
    }

    private func rubricParagraphs(_ paragraphs: [NSAttributedString], prefix: String) -> some View {
        ForEach(Array(paragraphs.enumerated()), id: \.offset) { idx, nsAttr in
            ClippableText(
                attributed: nsAttr, contentKey: AnyHashable("\(prefix)-\(group.groupIndex)-\(idx)-\(nsAttr.string)"),
                menuTitle: "题组说明", clip: clipContext
            )
        }
    }

    @ViewBuilder
    private func questionSheetContent(
        groupType: String, validNums: Set<Int>, sortedValidNums: [Int], sheetModel: CachedGroupSheetModel
    ) -> some View {
        switch groupType {
        case "gap_fill", "summary_word_bank", "word_bank":
            if !trimmedSharedStem.isEmpty {
                notesAndSummarySheetView(groupType: groupType, noteLines: sheetModel.noteLines)
            } else {
                flatNumberedStatementsView(validNums: validNums, sortedValidNums: sortedValidNums)
            }
        case "heading", "headings", "list_of_headings",
             "matching", "match", "feature_matching", "info_matching", "paragraph_matching",
             "map", "map_labeling", "diagram", "diagram_labeling":
            VStack(alignment: .leading, spacing: 0) {
                if !group.options.isEmpty { SharedOptionPoolView(group: group, clipContext: clipContext).equatable() }
                itemSheetList(
                    spacing: DS.Space.s4, topPadding: group.options.isEmpty ? DS.Space.s4 : 0,
                    validNums: validNums, sortedValidNums: sortedValidNums
                ) { item, meta, isSelected, select in
                    numberedStatementText(
                        numberLabel: "\(item.qNum)", stem: meta.stem.isEmpty ? "Question \(item.qNum)" : meta.stem,
                        isSelected: isSelected, onTap: select
                    )
                }
            }
            .reviewLeadingFill()
        case "mcq", "multiple_choice", "single_choice":
            itemSheetList(spacing: DS.Space.s6, validNums: validNums, sortedValidNums: sortedValidNums) { item, meta, isSelected, select in
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    numberedStatementText(
                        numberLabel: "\(item.qNum)", stem: meta.stem.isEmpty ? "Question \(item.qNum)" : meta.stem,
                        isSelected: isSelected, onTap: select
                    )
                    mcqOptionsList(
                        recoveryBundle.optionsByQNum[item.qNum] ?? meta.decodedOptions,
                        leadingPadding: DS.Space.qNumColumn, onTap: select
                    )
                }
                .reviewLeadingFill()
            }
        case "multi_mcq", "multiple_selection":
            multiSelectSheetView(validNums: validNums, sortedValidNums: sortedValidNums)
        default:
            flatNumberedStatementsView(validNums: validNums, sortedValidNums: sortedValidNums)
        }
    }

    private func inlineBlankClippableText(
        blank: CachedBlankLine, keyPrefix: String, activeQNum: Int?, menuTitle: String, onTap: (() -> Void)?
    ) -> some View {
        let containsSelected = activeQNum.map(blank.blankQNums.contains) ?? false
        let attr = containsSelected
            ? ReviewFormatting.nsInlineBlankAttributedString(
                lineText: blank.text, validQuestionNumbers: blank.validQuestionNumbers, selectedQNum: activeQNum,
                baseFont: blank.isStrong ? DS.Font.nsBodyStrong : DS.Font.nsBody, baseColor: DS.Color.nsInk
            )
            : blank.unselectedNSAttributed()
        return ClippableText(
            attributed: attr, contentKey: AnyHashable("\(keyPrefix)-\(containsSelected ? (activeQNum ?? -1) : -1)-\(blank.text)"),
            menuTitle: menuTitle, fillsWidth: true, clip: clipContext, onTap: onTap
        )
    }

    private func notesAndSummarySheetView(groupType: String, noteLines: [CachedNoteLine]) -> some View {
        let activeQNum = selectedQNumInGroup
        return VStack(alignment: .leading, spacing: 0) {
            LazyVStack(alignment: .leading, spacing: DS.Space.s2) {
                ForEach(Array(noteLines.enumerated()), id: \.offset) { index, entry in
                    let lineQNums = entry.blank.blankQNums
                    let tapHandler: (() -> Void)? = lineQNums.isEmpty ? nil : {
                        if let current = activeQNum, let idx = lineQNums.firstIndex(of: current), lineQNums.count > 1 {
                            onSelectQuestionNumber(lineQNums[(idx + 1) % lineQNums.count])
                        } else if let first = lineQNums.first {
                            onSelectQuestionNumber(first)
                        }
                    }
                    let bodyView = notesLineBody(
                        entry: entry, index: index,
                        previousIsHeading: index > 0 && noteLines[index - 1].line.kind == .heading,
                        activeQNum: activeQNum, onTapLine: tapHandler
                    )
                    if let tapHandler {
                        if clipContext != nil {
                            bodyView.background(Color.clear.contentShape(Rectangle()).onTapGesture(perform: tapHandler))
                        } else {
                            bodyView.contentShape(Rectangle()).onTapGesture(perform: tapHandler)
                        }
                    } else {
                        bodyView
                    }
                }
            }
            .reviewLeadingFill()
            .padding(.top, DS.Space.s4)
            if (groupType == "summary_word_bank" || groupType == "word_bank"), !group.options.isEmpty {
                SharedOptionPoolView(
                    group: group, clipContext: clipContext,
                    topPadding: DS.Space.s6, bottomPadding: visibleQuestions.isEmpty ? DS.Space.s6 : 0
                )
                .equatable()
            }
        }
        .reviewLeadingFill()
    }

    @ViewBuilder
    private func notesLineBody(
        entry: CachedNoteLine, index: Int, previousIsHeading: Bool, activeQNum: Int?, onTapLine: (() -> Void)?
    ) -> some View {
        switch entry.line.kind {
        case .heading:
            Group {
                if entry.blank.blankQNums.isEmpty {
                    ClippableText(entry.line.text, style: .bodyStrong, menuTitle: "整行", clip: clipContext, onTap: onTapLine)
                } else {
                    inlineBlankClippableText(
                        blank: entry.blank, keyPrefix: "note-h-\(group.groupIndex)-\(index)",
                        activeQNum: activeQNum, menuTitle: "整行", onTap: onTapLine
                    )
                }
            }
            .reviewLeadingFill().padding(.top, (index == 0 || previousIsHeading) ? 0 : DS.Space.s3)
        case .bullet:
            HStack(alignment: .top, spacing: DS.Space.s3) {
                Circle().fill(DS.Color.inkSecondary).frame(width: 4, height: 4).frame(width: 4, height: 18, alignment: .center)
                inlineBlankClippableText(
                    blank: entry.blank, keyPrefix: "note-b-\(group.groupIndex)-\(index)",
                    activeQNum: activeQNum, menuTitle: "整行", onTap: onTapLine
                )
            }
            .reviewLeadingFill().padding(.leading, DS.Space.s2)
        case .paragraph:
            inlineBlankClippableText(
                blank: entry.blank, keyPrefix: "note-p-\(group.groupIndex)-\(index)",
                activeQNum: activeQNum, menuTitle: "整段", onTap: onTapLine
            )
        }
    }

    private func itemSheetList<RowContent: View>(
        spacing: CGFloat, topPadding: CGFloat = DS.Space.s4, validNums: Set<Int>, sortedValidNums: [Int],
        @ViewBuilder row: @escaping (QuestionItem, CachedQuestionSheetItem, Bool, @escaping () -> Void) -> RowContent
    ) -> some View {
        LazyVStack(alignment: .leading, spacing: spacing) {
            ForEach(allGroupQuestions) { item in
                let isSelected = item.id == selectedQuestionId
                let select = { onSelectQuestionNumber(item.qNum) }
                let meta = QuestionGroupSheetCache.itemMeta(
                    for: item, resolvedRawStem: resolvedQuestionStem(for: item),
                    validQuestionNumbers: validNums, sortedValidNums: sortedValidNums
                )
                selectableQuestionSheetRow(isSelected: isSelected, onTap: select) { row(item, meta, isSelected, select) }
            }
        }
        .reviewLeadingFill().padding(.top, topPadding)
    }

    private func multiSelectSheetView(validNums: Set<Int>, sortedValidNums: [Int]) -> some View {
        let rangeLabel = qStart == qEnd ? "\(qStart)" : "\(qStart)–\(qEnd)"
        let rangeKeyWidth: CGFloat = qStart == qEnd ? DS.Space.s6 : DS.Space.hangingGutter
        let promptText = !trimmedSharedStem.isEmpty ? trimmedSharedStem : (allGroupQuestions.first.map(resolvedQuestionStem) ?? "")
        let isGroupSelected = selectedQNumInGroup != nil
        let select = {
            if let target = visibleQuestions.first ?? allGroupQuestions.first { onSelectQuestionNumber(target.qNum) }
        }
        return selectableQuestionSheetRow(isSelected: isGroupSelected, onTap: select) {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                numberedStatementText(
                    numberLabel: rangeLabel, keyWidth: rangeKeyWidth, stem: promptText, isSelected: isGroupSelected, onTap: select
                )
                mcqOptionsList(
                    multiMCQOptions(validNums: validNums, sortedValidNums: sortedValidNums),
                    leadingPadding: rangeKeyWidth + DS.Space.s2, onTap: select
                )
            }
            .reviewLeadingFill()
        }
        .padding(.top, DS.Space.s4)
    }

    private func flatNumberedStatementsView(validNums: Set<Int>, sortedValidNums: [Int]) -> some View {
        let activeQNum = selectedQNumInGroup
        return itemSheetList(
            spacing: DS.Space.s4, validNums: validNums, sortedValidNums: sortedValidNums
        ) { item, meta, isSelected, select in
            if let blank = meta.blank {
                let blankText = inlineBlankClippableText(
                    blank: blank, keyPrefix: "stmt-blank-\(item.id)", activeQNum: activeQNum, menuTitle: "题干", onTap: select
                )
                if meta.startsWithOwnBlank {
                    blankText
                } else {
                    HStack(alignment: .top, spacing: DS.Space.s2) {
                        numberLabelText("\(item.qNum)", width: DS.Space.s6, isSelected: isSelected)
                        blankText
                    }
                    .reviewLeadingFill()
                }
            } else {
                numberedStatementText(
                    numberLabel: "\(item.qNum)", stem: meta.stem.isEmpty ? "Question \(item.qNum)" : meta.stem,
                    isSelected: isSelected, onTap: select
                )
            }
        }
    }

    @ViewBuilder
    private func selectableQuestionSheetRow<Content: View>(
        isSelected: Bool, onTap: @escaping () -> Void, @ViewBuilder content: () -> Content
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        let fillColor = isSelected ? DS.Color.fillHover : Color.clear
        if clipContext != nil {
            content().background(shape.fill(fillColor).padding(-DS.Space.s2).contentShape(shape).onTapGesture(perform: onTap))
        } else {
            content()
                .dsFlushRailPill(fill: fillColor, leadingOutset: DS.Space.s2, trailingOutset: DS.Space.s2, verticalOutset: DS.Space.s2)
                .onTapGesture(perform: onTap)
        }
    }

    private func numberLabelText(_ label: String, width: CGFloat, isSelected: Bool) -> some View {
        Text(label)
            .font(DS.Font.bodyStrongTabular).foregroundStyle(isSelected ? DS.Color.accent : DS.Color.ink)
            .lineLimit(1).frame(width: width, alignment: .leading).fixedSize(horizontal: true, vertical: false)
    }

    private func numberedStatementText(
        numberLabel: String, keyWidth: CGFloat = DS.Space.s6, stem: String, isSelected: Bool, onTap: (() -> Void)? = nil
    ) -> some View {
        HStack(alignment: .top, spacing: DS.Space.s2) {
            numberLabelText(numberLabel, width: keyWidth, isSelected: isSelected)
            if !stem.isEmpty { ClippableText(stem, menuTitle: "题干", clip: clipContext, onTap: onTap) }
        }
        .reviewLeadingFill()
    }

    @ViewBuilder
    private func mcqOptionsList(_ options: [QuestionOption], leadingPadding: CGFloat, onTap: (() -> Void)?) -> some View {
        if !options.isEmpty {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                ForEach(options) { opt in
                    HangingKeyRow(key: opt.key, keyWidth: DS.Space.s4) {
                        ClippableText(opt.text, menuTitle: "选项", clip: clipContext, onTap: onTap)
                    }
                }
            }
            .reviewLeadingFill()
            .padding(.leading, leadingPadding)
        }
    }

    private var answerBreakdownSection: some View {
        LazyVStack(alignment: .leading, spacing: DS.Space.s6) {
            ForEach(visibleQuestions) { item in
                QuestionReviewCard(
                    item: item, skill: skill, paraphraseSourceHeader: paraphraseSourceHeader,
                    isSelected: item.id == selectedQuestionId, predecodedAnchor: predecodedAnchorsByQId[item.id],
                    audioTimestampSec: audioTimestampProvider?(item), isAudioReady: isAudioReady,
                    focusCoordinator: focusCoordinator, scrollSpaceName: scrollSpaceName,
                    viewportHeight: viewportHeight, contentWidth: contentWidth, clipContext: clipContext,
                    onSelect: { onSelectQuestion(item) }, onToggleGuessed: { onToggleGuessed(item) },
                    onUpdateErrorType: { onUpdateErrorType(item, $0) },
                    onPlayAudio: onPlayAudio.map { h in { h(item) } },
                    onTapParaphrase: onTapParaphrase.map { h in { h(item, $0) } },
                    onQuickClipParaphrase: onQuickClipParaphrase.map { h in { h(item, $0) } }
                )
                .id("question-\(item.id)")
            }
        }
        .reviewLeadingFill()
    }

    private func resolvedQuestionStem(for item: QuestionItem) -> String {
        recoveryBundle.cleanStemByQNum[item.qNum]?.nonEmptyReview
            ?? QuestionPromptClue.extract(qNum: item.qNum, questionText: item.questionText)
    }

    fileprivate static func matchesInlineBlank(in text: String, range: NSRange) -> Bool {
        ReviewFormatting.inlineBlankRegex?.firstMatch(in: text, range: range) != nil
    }

    fileprivate static func startsWithOwnBlank(in text: String, range: NSRange, qNum: Int) -> Bool {
        guard let match = leadingBlankRegex?.firstMatch(in: text, range: range),
              match.numberOfRanges >= 2, let numRange = Range(match.range(at: 1), in: text) else { return false }
        return Int(text[numRange]) == qNum
    }

    fileprivate static func blankQuestionNumbers(in lineText: String, validQuestionNumbers: Set<Int>) -> [Int] {
        guard let regex = ReviewFormatting.inlineBlankRegex else { return [] }
        var seen = Set<Int>()
        return regex.matches(in: lineText, range: NSRange(lineText.startIndex..., in: lineText)).compactMap { match in
            guard match.numberOfRanges >= 2, let range = Range(match.range(at: 1), in: lineText),
                  let qNum = Int(lineText[range]), validQuestionNumbers.contains(qNum), seen.insert(qNum).inserted else { return nil }
            return qNum
        }
    }
}
