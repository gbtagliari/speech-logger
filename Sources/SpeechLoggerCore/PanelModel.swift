import Foundation

/// Which terminal items the panel lists, picked by the selector above them.
/// It narrows *Precisam de você* and *Prontos*; *Acontecendo agora* ignores it.
public enum PanelFilter: String, CaseIterable, Sendable {
    case all
    case dictations
    case braindumps

    /// The pt-BR segment label.
    public var label: String {
        switch self {
        case .all: return "todos"
        case .dictations: return "ditados"
        case .braindumps: return "dumps"
        }
    }

    func admits(_ mode: ItemMode) -> Bool {
        switch self {
        case .all: return true
        case .dictations: return mode == .dictation
        case .braindumps: return mode == .braindump
        }
    }
}

/// The filter the panel opened with last time. Persisted so reopening the panel, or
/// relaunching the app, keeps the view the user picked.
public struct PanelFilterPreference {
    private let defaults: UserDefaults
    static let key = "panelFilter"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The stored filter, or `.all` when none is stored or the value is unknown.
    public var value: PanelFilter {
        get { defaults.string(forKey: Self.key).flatMap(PanelFilter.init) ?? .all }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.key) }
    }
}

/// The menubar panel as a pure value, built from the item list. Three sections mirror
/// the panel's three headings, so the SwiftUI view is a thin render of this model and
/// the sectioning/ordering/labelling logic stays testable here.
///
/// - *Acontecendo agora* (`live`): the recording clock plus queued / transcribing /
///   organizing, newest first, making the lane model the hero. Both modes share the
///   serial lane, so the filter never applies here.
/// - *Precisam de você* (`needsYou`): failed and cancelled items of both modes, newest
///   first, with retry offered only where there is something to resume. First of the
///   two settled sections, because each row asks the user to act.
/// - *Prontos* (`ready`): organized braindumps and transcribed dictations in one list,
///   newest first, each with a clamped preview of its copyable output.
///
/// The filter narrows the two terminal sections by mode. It replaced a separate
/// dictation section (#44): with a selector, the user decides when dictations show
/// among braindumps instead of the panel deciding it for them.
public struct PanelModel: Equatable, Sendable {
    public let live: [LiveRow]
    public let needsYou: [NeedsRow]
    public let ready: [ReadyRow]
    /// Some item of either mode is terminal. The selector shows only then: before
    /// anything finishes there is nothing for it to narrow.
    public let hasTerminalItems: Bool

    public init(
        live: [LiveRow], needsYou: [NeedsRow], ready: [ReadyRow], hasTerminalItems: Bool
    ) {
        self.live = live
        self.needsYou = needsYou
        self.ready = ready
        self.hasTerminalItems = hasTerminalItems
    }

    /// Nothing to show under the current filter.
    public var isEmpty: Bool {
        live.isEmpty && ready.isEmpty && needsYou.isEmpty
    }

    /// Terminal items exist, and the filter hides every one of them. Worded apart
    /// from an empty panel, which means nothing has finished yet.
    public var isFilteredOut: Bool {
        hasTerminalItems && ready.isEmpty && needsYou.isEmpty
    }

    /// A row of the live pipeline. `kind` distinguishes the recording clock (red,
    /// with its own live seconds) from the drip-fed lanes (an indeterminate bar).
    public struct LiveRow: Equatable, Sendable, Identifiable {
        public enum Kind: Equatable, Sendable {
            case recording
            /// 1-based FIFO position in the serial transcription lane.
            case queued(position: Int)
            case transcribing
            case organizing
        }

        public let id: String
        public let kind: Kind
        /// The pt-BR stage label ("Gravando", "Na fila · 2º", "Transcrevendo", …).
        public let label: String
    }

    /// A happy-path terminal row: an organized braindump or a transcribed dictation.
    /// Clicking it copies the output. `mode` picks the glyph.
    public struct ReadyRow: Equatable, Sendable, Identifiable {
        public let id: String
        public let mode: ItemMode
        public let preview: String
        /// True for a braindump (its audio is always there, #24); false for a
        /// dictation, which has no LLM run to start over (#41).
        public let isReprocessable: Bool
        public let timeText: String
    }

    /// A row that needs the user: `failed` (amber, reason) or `cancelled` (grey,
    /// stage). `isRetryable` is false when the death has nothing to resume (a
    /// recording-stage failure), so the view hides retry and offers delete only. On a
    /// dictation, retry can only mean re-transcribe the retained audio.
    public struct NeedsRow: Equatable, Sendable, Identifiable {
        public enum Kind: Equatable, Sendable { case failed, cancelled }

        public let id: String
        public let mode: ItemMode
        public let kind: Kind
        /// The pt-BR line ("Falhou · sem fala detectada" / "Cancelado na organização").
        public let label: String
        public let isRetryable: Bool
        /// Whether the row offers "Reprocessar" — a full re-run from the audio (#24).
        /// Carried separately from `isRetryable` because the two answer different
        /// questions ("a stage to resume?" vs "audio to run again?"). Never true for a
        /// dictation, which has no LLM run to start over (#41).
        public let isReprocessable: Bool
        /// "ditado" or "dump" under the `all` filter, where a failure looks the same
        /// in both modes; nil under a mode filter, which already says which it is.
        public let modeLabel: String?
        public let timeText: String
    }

    /// Build the model from the current items.
    ///
    /// - Parameters:
    ///   - items: every log item (any order; sectioning and ordering happen here).
    ///   - filter: which modes the settled sections list. Live rows ignore it.
    ///   - now: the reference instant for the relative-time stamps.
    ///   - outputText: the item's copyable output, looked up by id — the final pass-2
    ///     text for a braindump, the raw transcript for a dictation. Kept a closure so
    ///     the pure builder never touches the store; the app injects a
    ///     `store.outputText(for:)` read and tests inject a stub.
    public static func build(
        items: [Item],
        filter: PanelFilter = .all,
        now: Date,
        outputText: (String) -> String?
    ) -> PanelModel {
        // FIFO order matches the serial transcription lane's arrival order, so the
        // oldest queued item is 1º in line.
        let queued = items
            .filter { $0.state == .queued }
            .sorted { sortKey($0) < sortKey($1) }
        let position = Dictionary(
            uniqueKeysWithValues: queued.enumerated().map { ($0.element.id, $0.offset + 1) })

        let newestFirst = items.sorted { sortKey($0) > sortKey($1) }

        // `liveRow` returns nil for terminal states, so "liveness" is defined in one
        // place and the compactMap drops non-live items without a second predicate.
        let live = newestFirst.compactMap { liveRow($0, position: position[$0.id]) }

        let terminal = newestFirst.filter { $0.state.isTerminal }
        let shown = terminal.filter { filter.admits($0.meta.mode) }

        let needsYou = shown
            .filter { $0.state == .failed || $0.state == .cancelled }
            .map { needsRow($0, showsMode: filter == .all, now: now) }

        // `transcribed` and `organized` are each one mode's happy terminal
        // (`ItemMode.reaches`), so the state test alone admits both modes.
        let ready = shown
            .filter { $0.state == .organized || $0.state == .transcribed }
            .map { item in
                ReadyRow(
                    id: item.id,
                    mode: item.meta.mode,
                    preview: ReadyPreview.clamp(outputText(item.id) ?? ""),
                    isReprocessable: item.isReprocessable,
                    timeText: CompactRelativeTime.text(from: item.meta.created, now: now))
            }

        return PanelModel(
            live: live, needsYou: needsYou, ready: ready, hasTerminalItems: !terminal.isEmpty)
    }

    // MARK: - Row construction

    /// The live row for a pipeline state, or nil for a terminal state (which belongs
    /// to *Prontos* or *Precisam de você*, not the live section).
    private static func liveRow(_ item: Item, position: Int?) -> LiveRow? {
        switch item.state {
        case .recording:
            return LiveRow(id: item.id, kind: .recording, label: "Gravando")
        case .queued:
            let pos = position ?? 1
            return LiveRow(id: item.id, kind: .queued(position: pos), label: "Na fila · \(pos)º")
        case .transcribing:
            return LiveRow(id: item.id, kind: .transcribing, label: "Transcrevendo")
        case .organizing:
            return LiveRow(id: item.id, kind: .organizing, label: "Organizando")
        case .transcribed, .organized, .failed, .cancelled:
            return nil
        }
    }

    private static func needsRow(_ item: Item, showsMode: Bool, now: Date) -> NeedsRow {
        NeedsRow(
            id: item.id,
            mode: item.meta.mode,
            kind: item.state == .cancelled ? .cancelled : .failed,
            label: deathLabel(item),
            isRetryable: item.isRetryable, isReprocessable: item.isReprocessable,
            modeLabel: showsMode ? modeLabel(item.meta.mode) : nil,
            timeText: CompactRelativeTime.text(from: item.meta.created, now: now))
    }

    /// The pt-BR line for a dead item, the same for both modes: a cancellation names
    /// where the user stopped it, a failure names why it broke.
    private static func deathLabel(_ item: Item) -> String {
        item.state == .cancelled
            ? "Cancelado na \(stageLabel(item.meta.stoppedAt?.stage))"
            : "Falhou · \(reasonLabel(item.meta.error?.reason))"
    }

    // MARK: - pt-BR labels

    private static func modeLabel(_ mode: ItemMode) -> String {
        switch mode {
        case .dictation: return "ditado"
        case .braindump: return "dump"
        }
    }

    private static func reasonLabel(_ reason: FailureReason?) -> String {
        switch reason {
        case .emptyOutput: return "saída vazia"
        case .cliError: return "erro no processamento"
        case .missingBinary: return "dependência ausente"
        case .interrupted: return "interrompido"
        case .timeout: return "tempo esgotado"
        // Names the device as the culprit, where "saída vazia" names nothing. Which
        // device it was lives in the error's detail, one Finder click away.
        case .deviceUnavailable: return "microfone não entregou áudio"
        case nil: return "erro desconhecido"
        }
    }

    private static func stageLabel(_ stage: Stage?) -> String {
        switch stage {
        case .recording: return "gravação"
        case .transcription: return "transcrição"
        case .pass1, .pass2: return "organização"
        case nil: return "processamento"
        }
    }

    // MARK: - Ordering

    /// The total-order key: by creation time, with the ULID id breaking a same-instant
    /// tie. Compared with `>` for newest-first (the display order) and `<` for FIFO
    /// (the transcription lane's arrival order).
    private static func sortKey(_ item: Item) -> (Date, String) {
        (item.meta.created, item.id)
    }
}
