import Foundation
import Testing

@testable import SpeechLoggerCore

/// The panel is three sections built purely from the item list:
/// *Acontecendo agora* (recording + queued/transcribing/organizing, both modes, never
/// filtered), *Precisam de você* (failed + cancelled of both modes, with retry only where
/// there is something to resume), and *Prontos* (organized braindumps and transcribed
/// dictations in one list, newest first). The filter narrows the last two by mode.
struct PanelModelTests {
    private let base = Date(timeIntervalSince1970: 1_000_000)

    /// An item at `id`/`created` in a given state, with the error/stoppedAt a failed
    /// or cancelled item needs to be (non-)retryable.
    private func item(
        _ id: String, created: Date, state: ItemState, mode: ItemMode = .braindump,
        failedStage: Stage? = nil, reason: FailureReason = .cliError, cancelledStage: Stage? = nil
    ) -> Item {
        var meta = ItemMeta(state: state, mode: mode, created: created)
        if state == .failed, let stage = failedStage {
            meta = ItemMeta.recording(created: created, mode: mode)
                .failing(stage: stage, reason: reason, detail: nil, at: created)
        }
        if state == .cancelled, let stage = cancelledStage {
            meta = ItemMeta.recording(created: created, mode: mode)
                .cancelling(stage: stage, at: created)
        }
        return Item(id: id, meta: meta)
    }

    private func noText(_: String) -> String? { nil }

    @Test("each state lands in its section")
    func sectionsSplitByState() {
        let items = [
            item("rec", created: base, state: .recording),
            item("q", created: base, state: .queued),
            item("t", created: base, state: .transcribing),
            item("o", created: base, state: .organizing),
            item("done", created: base, state: .organized),
            item("f", created: base, state: .failed, failedStage: .pass1),
            item("c", created: base, state: .cancelled, cancelledStage: .pass2),
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(Set(model.live.map(\.id)) == ["rec", "q", "t", "o"])
        #expect(model.ready.map(\.id) == ["done"])
        #expect(Set(model.needsYou.map(\.id)) == ["f", "c"])
    }

    @Test("live rows are newest first, and recording carries the recording kind")
    func liveNewestFirst() {
        let items = [
            item("old", created: base, state: .transcribing),
            item("new", created: base.addingTimeInterval(10), state: .recording),
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(model.live.map(\.id) == ["new", "old"])
        #expect(model.live.first?.kind == .recording)
        #expect(model.live.first?.label == "Gravando")
    }

    @Test("queued items get a 1-based FIFO position, oldest first in line")
    func queuePositions() {
        let items = [
            item("second", created: base.addingTimeInterval(5), state: .queued),
            item("first", created: base, state: .queued),
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        let first = model.live.first { $0.id == "first" }
        let second = model.live.first { $0.id == "second" }
        #expect(first?.kind == .queued(position: 1))
        #expect(first?.label == "Na fila · 1º")
        #expect(second?.kind == .queued(position: 2))
        #expect(second?.label == "Na fila · 2º")
    }

    @Test("transcribing and organizing carry their pt-BR labels")
    func inflightLabels() {
        let items = [
            item("t", created: base, state: .transcribing),
            item("o", created: base.addingTimeInterval(1), state: .organizing),
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(model.live.first { $0.id == "t" }?.label == "Transcrevendo")
        #expect(model.live.first { $0.id == "o" }?.label == "Organizando")
    }

    @Test("ready rows are newest first with a clamped preview and a time stamp")
    func readyRows() {
        let items = [
            item("older", created: base, state: .organized),
            item("newer", created: base.addingTimeInterval(3600), state: .organized),
        ]
        let text: (String) -> String? = { id in
            id == "newer" ? "texto novo" : String(repeating: "a", count: 500)
        }
        let model = PanelModel.build(items: items, now: base.addingTimeInterval(7200), outputText: text)
        #expect(model.ready.map(\.id) == ["newer", "older"])
        #expect(model.ready.first?.preview == "texto novo")
        #expect(model.ready.first?.timeText == "1 h")
        // The long one is clamped.
        #expect(model.ready.last?.preview.hasSuffix("…") == true)
        #expect(model.ready.last?.timeText == "2 h")
    }

    @Test("a failed item shows the reason and, off the recording stage, is retryable")
    func failedRetryable() {
        let items = [item("f", created: base, state: .failed, failedStage: .pass1, reason: .cliError)]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        let row = try! #require(model.needsYou.first)
        #expect(row.kind == .failed)
        #expect(row.label == "Falhou · erro no processamento")
        #expect(row.isRetryable)
    }

    @Test("a failure at the recording stage is not retryable: no audio survived it")
    func recordingFailureNotRetryable() {
        // The only recording-stage failure left is a broken encode. `no_speech` is
        // gone (#46): a recording with no speech in it is discarded, never failed.
        let items = [
            item("f", created: base, state: .failed, failedStage: .recording, reason: .cliError)
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        let row = try! #require(model.needsYou.first)
        #expect(row.label == "Falhou · erro no processamento")
        #expect(!row.isRetryable)
    }

    @Test("a cancelled item shows the stage it stopped at and is retryable off recording")
    func cancelledRow() {
        let items = [item("c", created: base, state: .cancelled, cancelledStage: .transcription)]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        let row = try! #require(model.needsYou.first)
        #expect(row.kind == .cancelled)
        #expect(row.label == "Cancelado na transcrição")
        #expect(row.isRetryable)
    }

    @Test("a death off the recording stage offers reprocess: its audio survived (#24)")
    func needsRowReprocessable() {
        let items = [item("f", created: base, state: .failed, failedStage: .pass2, reason: .cliError)]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(try! #require(model.needsYou.first).isReprocessable)
    }

    @Test("a recording-stage death offers neither retry nor reprocess: there is no audio")
    func recordingDeathOffersNothing() {
        let items = [
            item("f", created: base, state: .failed, failedStage: .recording, reason: .cliError)
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        let row = try! #require(model.needsYou.first)
        #expect(!row.isRetryable)
        #expect(!row.isReprocessable)
    }

    @Test("needs-you rows are newest first")
    func needsYouNewestFirst() {
        let items = [
            item("old", created: base, state: .failed, failedStage: .pass1),
            item("new", created: base.addingTimeInterval(10), state: .cancelled, cancelledStage: .pass2),
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(model.needsYou.map(\.id) == ["new", "old"])
    }

    @Test("an empty list yields an empty model")
    func emptyModel() {
        let model = PanelModel.build(items: [], now: base, outputText: noText)
        #expect(model.isEmpty)
    }

    // MARK: - Dictations and the filter

    @Test("finished dictations and organized braindumps share Prontos, newest first")
    func readyMixesBothModes() {
        let items = [
            item("b-old", created: base, state: .organized),
            item("d-mid", created: base.addingTimeInterval(10), state: .transcribed, mode: .dictation),
            item("b-new", created: base.addingTimeInterval(20), state: .organized),
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(model.ready.map(\.id) == ["b-new", "d-mid", "b-old"])
        #expect(model.ready.map(\.mode) == [.braindump, .dictation, .braindump])
    }

    @Test("dead dictations join Precisam de você with the braindumps, newest first")
    func needsYouMixesBothModes() {
        let items = [
            item("b-f", created: base, state: .failed, failedStage: .pass1),
            item("d-f", created: base.addingTimeInterval(10), state: .failed, mode: .dictation,
                failedStage: .transcription, reason: .emptyOutput),
            item("d-c", created: base.addingTimeInterval(20), state: .cancelled, mode: .dictation,
                cancelledStage: .transcription),
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(model.needsYou.map(\.id) == ["d-c", "d-f", "b-f"])
        let failed = try! #require(model.needsYou.first { $0.id == "d-f" })
        #expect(failed.mode == .dictation)
        #expect(failed.label == "Falhou · saída vazia")
        #expect(failed.isRetryable)
        // Reprocess restarts the LLM run, and a dictation has none (#41).
        #expect(!failed.isReprocessable)
    }

    @Test("a finished dictation shows its clamped transcript as its preview")
    func doneDictationPreview() {
        let items = [item("d", created: base, state: .transcribed, mode: .dictation)]
        let text: (String) -> String? = { _ in String(repeating: "a", count: 500) }
        let model = PanelModel.build(
            items: items, now: base.addingTimeInterval(3600), outputText: text)
        let row = try! #require(model.ready.first)
        #expect(row.preview.hasSuffix("…"))
        #expect(row.timeText == "1 h")
    }

    @Test("the dictations filter keeps only dictations in Prontos and Precisam de você")
    func dictationsFilter() {
        let items = mixedLog()
        let model = PanelModel.build(
            items: items, filter: .dictations, now: base, outputText: noText)
        #expect(model.ready.map(\.id) == ["d-done"])
        #expect(model.needsYou.map(\.id) == ["d-f"])
    }

    @Test("the braindumps filter keeps only braindumps in Prontos and Precisam de você")
    func braindumpsFilter() {
        let items = mixedLog()
        let model = PanelModel.build(
            items: items, filter: .braindumps, now: base, outputText: noText)
        #expect(model.ready.map(\.id) == ["b-done"])
        #expect(model.needsYou.map(\.id) == ["b-f"])
    }

    @Test("the filter never touches Acontecendo agora: the lane is shared by both modes")
    func filterSparesLive() {
        let items = mixedLog()
        let model = PanelModel.build(
            items: items, filter: .braindumps, now: base, outputText: noText)
        #expect(Set(model.live.map(\.id)) == ["d-live", "b-live"])
    }

    @Test("a filter that hides every terminal item is told apart from an empty panel")
    func filteredOut() {
        let items = [item("b", created: base, state: .organized)]
        let model = PanelModel.build(
            items: items, filter: .dictations, now: base, outputText: noText)
        #expect(model.isFilteredOut)
        #expect(model.hasTerminalItems)
        #expect(model.isEmpty)
    }

    @Test("with only live items there is nothing for the filter to narrow")
    func onlyLiveHasNoTerminalItems() {
        let items = [item("rec", created: base, state: .recording)]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(!model.hasTerminalItems)
        #expect(!model.isFilteredOut)
        #expect(!model.isEmpty)
    }

    @Test("a cancelled dictation names the stage it stopped at and is retryable")
    func cancelledDictationRow() {
        let items = [
            item("c", created: base, state: .cancelled, mode: .dictation,
                cancelledStage: .transcription)
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        let row = try! #require(model.needsYou.first)
        #expect(row.kind == .cancelled)
        #expect(row.label == "Cancelado na transcrição")
        #expect(row.isRetryable)
    }

    @Test("a dictation that died at the recording stage has nothing to retry")
    func recordingDeathDictation() {
        let items = [
            item("d", created: base, state: .failed, mode: .dictation, failedStage: .recording)
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(!(try! #require(model.needsYou.first).isRetryable))
    }

    @Test("only a braindump in Prontos offers reprocess")
    func readyReprocessByMode() {
        let items = [
            item("b", created: base, state: .organized),
            item("d", created: base, state: .transcribed, mode: .dictation),
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(model.ready.first { $0.id == "b" }?.isReprocessable == true)
        #expect(model.ready.first { $0.id == "d" }?.isReprocessable == false)
    }

    @Test("dead rows name their mode under todos, and only there")
    func modeLabelOnlyUnderAll() {
        let items = mixedLog()
        let all = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(all.needsYou.first { $0.id == "d-f" }?.modeLabel == "ditado")
        #expect(all.needsYou.first { $0.id == "b-f" }?.modeLabel == "dump")
        let dumps = PanelModel.build(
            items: items, filter: .braindumps, now: base, outputText: noText)
        #expect(dumps.needsYou.allSatisfy { $0.modeLabel == nil })
    }

    @Test("an in-flight dictation is live, not settled")
    func inFlightDictationIsLive() {
        let items = [
            item("d", created: base.addingTimeInterval(10), state: .transcribing, mode: .dictation),
            item("b", created: base, state: .queued),
        ]
        let model = PanelModel.build(items: items, now: base, outputText: noText)
        #expect(model.live.map(\.id) == ["d", "b"])
        #expect(model.ready.isEmpty)
    }

    /// One settled item per mode and section, plus one in flight per mode.
    private func mixedLog() -> [Item] {
        [
            item("d-done", created: base, state: .transcribed, mode: .dictation),
            item("d-f", created: base, state: .failed, mode: .dictation, failedStage: .transcription),
            item("b-done", created: base, state: .organized),
            item("b-f", created: base, state: .failed, failedStage: .pass1),
            item("d-live", created: base, state: .transcribing, mode: .dictation),
            item("b-live", created: base, state: .organizing),
        ]
    }
}
