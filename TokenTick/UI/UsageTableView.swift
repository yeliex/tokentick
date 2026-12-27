import SwiftUI
import TokenTickCore

struct UsageDisplayRow: Identifiable, Sendable, Equatable {
    fileprivate enum Kind: Equatable, Sendable { case node, own, remaining(Int) }

    let summary: UsageSummary
    let thread: ThreadInfo?
    let grouping: UsageGrouping
    fileprivate let conversation: UsageConversation?
    fileprivate let kind: Kind
    fileprivate let parentID: String?
    private let parentTitle: String?
    let depth: Int

    init(summary: UsageSummary, thread: ThreadInfo?, grouping: UsageGrouping) {
        self.summary = summary; self.thread = thread; self.grouping = grouping
        conversation = nil; kind = .node; parentID = nil; parentTitle = nil; depth = 0
    }

    init(conversation: UsageConversation) {
        self.init(conversation, summary: conversation.summary, kind: .node, parent: nil)
    }

    fileprivate init(_ node: UsageConversation, summary: UsageSummary, kind: Kind, parent: Self?) {
        self.summary = summary; self.kind = kind; conversation = node; grouping = .thread
        thread = kind == .own ? node.ownThread : node.thread
        parentID = parent?.id; parentTitle = parent?.detailTitle; depth = (parent?.depth ?? -1) + 1
    }

    var id: String {
        let prefix = parentID.map { $0 + "/" } ?? ""
        switch kind {
        case .node: return prefix + ((conversation?.id ?? summary.group).map { "value:" + $0 } ?? "unknown")
        case .own: return prefix + "own"
        case .remaining: return prefix + "remaining"
        }
    }

    var isBranch: Bool { kind == .node && conversation?.children.isEmpty == false }
    var skydiveDay: String? { conversation?.skydiveDay }
    var isRemainder: Bool { if case .remaining = kind { true } else { false } }
    fileprivate var disclosureID: String { isRemainder ? parentID ?? id : id }

    var title: String {
        switch kind {
        case .own: return depth == 1 ? String(localized: "Main conversation") : String(localized: "Agent only")
        case .remaining(let count): return String(localized: "\(count) remaining")
        case .node:
            if grouping == .project { return UsageFormatting.project(summary.group) }
            if depth > 0 { return thread?.agentNickname ?? summary.group ?? String(localized: "Subagent") }
            return UsageFormatting.taskTitle(thread?.title, id: summary.group, parentTitle: thread?.parentTitle,
                                             parentID: thread?.parentThreadID, nickname: thread?.agentNickname)
        }
    }

    var detailTitle: String { parentTitle.map { $0 + " · " + title } ?? title }

    func focusedQuery(_ query: UsageQuery) -> UsageQuery {
        conversation?.focusedQuery(query, ownOnly: kind == .own) ?? query.focused(on: grouping, value: summary.group)
    }
}

struct ConversationExpansion {
    // Filter-driven disclosure should not alter the branches the user opened before searching.
    private var shown: [String: Int] = [:]
    private var searchOverrides: [String: Int] = [:]

    mutating func clearSearchOverrides() { searchOverrides.removeAll() }

    fileprivate func count(_ row: UsageDisplayRow, initialCount: Int) -> Int {
        row.conversation?.autoExpand == true ? searchOverrides[row.disclosureID] ?? initialCount : shown[row.disclosureID] ?? 0
    }

    fileprivate mutating func toggle(_ row: UsageDisplayRow, initialCount: Int) {
        let current = count(row, initialCount: initialCount)
        let next = row.isRemainder ? current + 10 : (current == 0 ? initialCount : 0)
        if row.conversation?.autoExpand == true { searchOverrides[row.disclosureID] = next }
        else { shown[row.disclosureID] = next == 0 ? nil : next }
    }

    fileprivate mutating func handle(_ key: KeyEquivalent, row: UsageDisplayRow, initialCount: Int, open: () -> Void) -> KeyPress.Result {
        if key == .return {
            if row.isRemainder { toggle(row, initialCount: initialCount) }
            else { open() }
            return .handled
        }
        let expanded = count(row, initialCount: initialCount) > 0
        guard row.isBranch, key == (expanded ? .leftArrow : .rightArrow) else { return .ignored }
        toggle(row, initialCount: initialCount)
        return .handled
    }

    func visibleRows(_ rows: [UsageDisplayRow], initialCount: Int) -> [UsageDisplayRow] {
        var result: [UsageDisplayRow] = []
        func append(_ row: UsageDisplayRow) {
            result.append(row)
            guard let node = row.conversation, row.isBranch else { return }
            let limit = count(row, initialCount: initialCount)
            guard limit > 0 else { return }
            if let own = node.own {
                result.append(UsageDisplayRow(node, summary: own, kind: .own, parent: row))
            }
            for child in node.children.prefix(limit) {
                append(UsageDisplayRow(child, summary: child.summary, kind: .node, parent: row))
            }
            let rest = node.children.dropFirst(limit)
            if !rest.isEmpty {
                result.append(UsageDisplayRow(node, summary: .combining(rest.map(\.summary)), kind: .remaining(rest.count), parent: row))
            }
        }
        for row in rows { append(row) }
        return result
    }
}

struct ConversationLabel: View {
    let row: UsageDisplayRow
    @Binding var expansion: ConversationExpansion
    let initialCount: Int
    var deviceName: String? = nil
    var open: () -> Void
    private var expanded: Bool { expansion.count(row, initialCount: initialCount) > 0 }

    private var subtitle: String? {
        if let day = row.skydiveDay { return day }
        if case .remaining(let count) = row.kind {
            return count > 10 ? String(localized: "Show 10 more") : String(localized: "Show all")
        }
        let project = row.depth == 0 ? UsageFormatting.project(row.thread?.projectName) : nil
        guard row.kind == .node, let node = row.conversation, node.totalAgentCount > 0 else { return project }
        let count = node.agentCount
        let agents = count < node.totalAgentCount ? String(localized: "\(count) of \(node.totalAgentCount) subagents")
            : count == 1 ? String(localized: "1 subagent") : String(localized: "\(count) subagents")
        return [project, agents].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 2) {
            if row.depth > 0 {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 0))
                    path.addLine(to: CGPoint(x: 0, y: 10))
                    path.addLine(to: CGPoint(x: 12, y: 10))
                }
                .stroke(.tertiary, lineWidth: 1)
                .frame(width: 14, height: 20)
                .padding(.leading, 10 + CGFloat(row.depth - 1) * 16)
                .accessibilityHidden(true)
            }
            if row.isBranch {
                Button { expansion.toggle(row, initialCount: initialCount) } label: {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 20, height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(expanded ? String(localized: "Collapse \(row.title)") : String(localized: "Expand \(row.title)"))
            } else if row.depth == 0 {
                Spacer().frame(width: 20)
            }
            Button {
                if row.isRemainder { expansion.toggle(row, initialCount: initialCount) }
                else { open() }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.title).lineLimit(1).fontWeight(row.isBranch && expanded ? .semibold : .regular)
                        if row.depth > 0 && row.kind == .node {
                            Text(String(localized: "Subagent")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let deviceName {
                        HStack(spacing: 4) {
                            Text(deviceName).truncationMode(.middle).help(deviceName)
                            if let subtitle {
                                Text("·")
                                Text(subtitle).help(subtitle)
                            }
                        }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(subtitle)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(row.detailTitle)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .return], phases: .down) { press in
            expansion.handle(press.key, row: row, initialCount: initialCount, open: open)
        }
    }
}

private extension UsageConversation {
    var showsAPIValue: Bool {
        summary.differingAPIAmount != nil || own?.differingAPIAmount != nil || children.contains(where: \.showsAPIValue)
    }
}

struct UsageTableView: View {
    let rows: [UsageDisplayRow]
    let isThread: Bool
    let hasMore: Bool
    let totalGroups: Int
    @Binding var selection: String?
    @Binding var page: Int
    @Binding var expansion: ConversationExpansion
    var openRow: (UsageDisplayRow) -> Void
    var showDetails: (UsageDisplayRow) -> Void

    var body: some View {
        let visible = isThread ? expansion.visibleRows(rows, initialCount: 10) : rows
        VStack(spacing: 0) {
            Table(visible, selection: $selection) {
                TableColumn(isThread ? String(localized: "Task") : String(localized: "Name")) { row in
                    if isThread {
                        ConversationLabel(row: row, expansion: $expansion, initialCount: 10) { openRow(row) }
                            .padding(.vertical, 3)
                    } else {
                        Button { openRow(row) } label: {
                            HStack {
                                Text(row.title).lineLimit(1)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).padding(.vertical, 3).help(row.title)
                    }
                }.width(min: 130, ideal: 200)
                TableColumn(rows.contains { $0.summary.skydiveSeconds != nil } ? String(localized: "Usage") : "Tokens") { row in
                    UsageQuantity(tokens: row.summary.reportedTokens, seconds: row.summary.skydiveSeconds)
                }.width(86)
                TableColumn(String(localized: "Subscription estimate")) { row in Text(UsageFormatting.money(row.summary.knownAmountNanoUSD)).monospacedDigit() }
                    .width(126)
                if rows.contains(where: { $0.conversation?.showsAPIValue ?? ($0.summary.differingAPIAmount != nil) }) {
                    TableColumn(String(localized: "API value")) { row in
                        if let api = row.summary.differingAPIAmount { Text(UsageFormatting.money(api)).monospacedDigit() }
                    }.width(96)
                }
                TableColumn(String(localized: "Requests")) { row in
                    Text(row.summary.reportedTokens == nil ? "—" : row.summary.records.formatted()).monospacedDigit()
                }.width(76)

                TableColumn(String(localized: "Details")) { row in
                    if !row.isRemainder {
                        Button(String(localized: "Details")) { showDetails(row) }.buttonStyle(.borderless)
                    }
                }.width(50)
            }.tableStyle(.inset(alternatesRowBackgrounds: false)).scrollContentBackground(.hidden)
                .onKeyPress(keys: [.leftArrow, .rightArrow, .return], phases: .down) { press in
                    guard isThread, let row = visible.first(where: { $0.id == selection }) else { return .ignored }
                    let result = expansion.handle(press.key, row: row, initialCount: 10) { openRow(row) }
                    if case .ignored = result, press.key == .leftArrow, let parentID = row.parentID {
                        selection = parentID
                        return .handled
                    }
                    return result
                }
            Divider()
            HStack {
                Text(String(localized: "Page \(totalGroups == 0 ? 0 : page + 1) of \((totalGroups + 99) / 100) · Total: \(totalGroups)")).foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "Previous")) { selection = nil; page -= 1 }.disabled(page == 0)
                Button(String(localized: "Next")) { selection = nil; page += 1 }.disabled(!hasMore)
            }.padding(12)
        }
    }
}
