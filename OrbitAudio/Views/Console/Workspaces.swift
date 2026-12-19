import SwiftUI

/// T08: what the sidebar offers. Raw values are the ids already stored in the `layout`/`hiddenTabs` preferences
/// (the Presets id is kept so nobody's saved layout or hidden-tab choice is lost); `title` is what is shown.
enum Workspace: String, CaseIterable, Identifiable {
    case equalizer = "Equalizer", enhance = "Enhance", space = "Space", analyze = "Analyze"
    case profiles = "Presets", output = "Output", mixer = "Mixer"
    var id: String { rawValue }

    var title: String { self == .profiles ? "Profiles" : rawValue }
    var symbol: String {
        switch self {
        case .equalizer: "slider.vertical.3"
        case .enhance: "wand.and.sparkles"
        case .space: "airpods.max"
        case .analyze: "waveform.path.ecg"
        case .profiles: "star"
        case .output: "hifispeaker"
        case .mixer: "speaker.wave.2"
        }
    }

    /// Sidebar groups, in order. Headers are drawn only for groups that currently have a workspace.
    enum Group: String, CaseIterable {
        case sound = "Sound", measure = "Measure", library = "Library", system = "System"
    }
    var group: Group {
        switch self {
        case .equalizer, .enhance, .space: .sound
        case .analyze: .measure
        case .profiles: .library
        case .output, .mixer: .system
        }
    }
    /// Reached through the collapsible "More" group in the Simple presentation; always one click or ⌘-number away.
    var isAdvanced: Bool { self == .mixer }

    /// Workspaces whose feature exists today. A pending workspace gets a case and a row here, but is not in this set,
    /// so it is never listed and there is never an empty tab. When its task lands, add it here (the test fails
    /// until its content is wired in `Panel.content`).
    static let landed: Set<Workspace> = [.equalizer, .space, .analyze, .enhance, .profiles, .output, .mixer]
    /// Why a workspace is not offered yet (shown in the README, never in the UI).
    static let pending: [Workspace: String] = [:]
}

enum Presentation: String, CaseIterable {
    case simple = "Simple", expert = "Expert"
}

/// Pure navigation rules, shared by the app and the tests. Nothing here touches the audio model.
enum WorkspaceNav {
    /// Smallest supported content size. Below this the Equalizer header and the footer would clip; the window cannot be shrunk past it.
    static let minimumSize = CGSize(width: 900, height: 560)
    static let separator = "|"
    static var defaultLayout: String { Workspace.allCases.map(\.rawValue).joined(separator: separator) }

    static func hiddenSet(_ hidden: String) -> Set<String> { Set(hidden.components(separatedBy: separator)) }

    /// Layout order of the workspaces to show: saved ids first (unknown or not-yet-landed ones dropped), then landed
    /// workspaces the saved layout has never heard of (a feature that landed after the layout was saved appears at its
    /// default place), minus hidden ones. Never empty.
    static func order(layout: String, hidden: String, landed: Set<Workspace> = Workspace.landed) -> [Workspace] {
        let hide = hiddenSet(hidden)
        var seen = Set<Workspace>(), saved = [Workspace]()
        for id in layout.components(separatedBy: separator) {
            if let w = Workspace(rawValue: id), landed.contains(w), seen.insert(w).inserted { saved.append(w) }
        }
        let fresh = Workspace.allCases.filter { landed.contains($0) && !seen.contains($0) }
        // New arrivals keep the position they have in the default order relative to their neighbours.
        var list = saved
        for w in fresh {
            let index = Workspace.allCases.firstIndex(of: w)!
            let before = list.lastIndex { Workspace.allCases.firstIndex(of: $0)! < index }
            list.insert(w, at: before.map { $0 + 1 } ?? 0)
        }
        let shown = list.filter { !hide.contains($0.rawValue) }
        return shown.isEmpty ? [landed.contains(.space) ? .space : (list.first ?? .space)] : shown
    }

    /// New hiddenTabs string after toggling `item`. The last visible workspace cannot be hidden.
    static func toggled(_ item: Workspace, visible on: Bool, hidden: String, layout: String, landed: Set<Workspace> = Workspace.landed) -> String {
        var h = hiddenSet(hidden); h.remove("")
        if on { h.remove(item.rawValue) }
        else if order(layout: layout, hidden: hidden, landed: landed).count > 1 { h.insert(item.rawValue) }
        return h.sorted().joined(separator: separator)
    }

    /// Selection after a layout/visibility change: keep it when still shown.
    static func reconcile(_ selection: Workspace?, in order: [Workspace]) -> Workspace {
        if let selection, order.contains(selection) { return selection }
        return order.first ?? .space
    }

    struct Section: Equatable {
        var group: Workspace.Group?     // nil = the collapsible "More" group
        var items: [Workspace]
        var collapsible: Bool
    }
    /// Sidebar structure. Simple tucks Mixer into a collapsed "More" section;
    /// Expert lists everything flat. Both contain exactly the same workspaces, so the view is only presentation.
    static func sections(_ order: [Workspace], presentation: Presentation) -> [Section] {
        var out = [Section]()
        for g in Workspace.Group.allCases {
            let items = order.filter { $0.group == g && (presentation == .expert || !$0.isAdvanced) }
            if !items.isEmpty { out.append(Section(group: g, items: items, collapsible: false)) }
        }
        let more = presentation == .simple ? order.filter(\.isAdvanced) : []
        if !more.isEmpty { out.append(Section(group: nil, items: more, collapsible: true)) }
        return out
    }

    /// ⌘1…⌘9 follow the order the sidebar shows top to bottom, so every workspace has a shortcut in either presentation.
    static func shortcutOrder(_ order: [Workspace], presentation: Presentation) -> [Workspace] {
        sections(order, presentation: presentation).flatMap(\.items)
    }
}

struct WorkspaceSidebar: View {
    let order: [Workspace]
    @Binding var selection: Workspace?
    let presentation: Presentation
    @State private var moreOpen = false

    var body: some View {
        let sections = WorkspaceNav.sections(order, presentation: presentation)
        List(selection: $selection) {
            ForEach(sections.indices, id: \.self) { i in
                let s = sections[i]
                if s.collapsible {
                    SwiftUI.Section(isExpanded: Binding(get: { moreOpen || s.items.contains { $0 == selection } }, set: { moreOpen = $0 })) {
                        rows(s.items)
                    } header: { Text("More") }
                } else {
                    SwiftUI.Section(s.group?.rawValue ?? "") { rows(s.items) }
                }
            }
        }
        .accessibilityLabel("Workspaces")
        .navigationSplitViewColumnWidth(min: 150, ideal: 180, max: 240)
    }

    private func rows(_ items: [Workspace]) -> some View {
        ForEach(items) { w in Label(w.title, systemImage: w.symbol).tag(w).accessibilityIdentifier("workspace-\(w.rawValue)") }
    }
}

/// Invisible ⌘1…⌘9 buttons (⌘ plus a number selects the nth sidebar row). Kept in the view tree so the shortcuts
/// work whichever control has focus; hidden from VoiceOver, which uses the sidebar itself.
struct WorkspaceShortcuts: View {
    let items: [Workspace]
    let select: (Workspace) -> Void
    let togglePresentation: () -> Void
    var body: some View {
        ZStack {
            Button("Toggle Simple/Expert") { togglePresentation() }.keyboardShortcut("e", modifiers: [.command, .option])
            ForEach(Array(items.prefix(9).enumerated()), id: \.offset) { i, w in
                Button(w.title) { select(w) }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
        }
        .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
}