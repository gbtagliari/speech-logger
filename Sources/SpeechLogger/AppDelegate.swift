import AVFoundation
import AppKit
import SpeechLoggerCore
import os

/// Assembles and owns the app: the item store, the menubar, the global hotkey, and
/// the recording pipeline (record → guard → encode → `queued`). The heavy logic
/// lives in `SpeechLoggerCore` behind seams (`RecordingCoordinator`, `HotkeyDetector`);
/// this target is the thin AppKit/AVFoundation wiring.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: "app.speech-logger", category: "app")

    private var store: ItemStore?
    private var coordinator: RecordingCoordinator?
    private var transcriptionLane: TranscriptionLane?
    private var organizationLane: OrganizationLane?
    private var pipelineController: PipelineController?
    private var hotkeyMonitor: HotkeyMonitor?
    private var menubar: MenubarController?
    private var readyNotifier: ReadyNotifier?
    /// The auto-paste guard (#43): armed by the key release that ends a dictation,
    /// disarmed by the first app activation after it. Held here because it is the one
    /// piece of state shared between the hotkey, the workspace observer and the
    /// transcription lane's delivery.
    private var autoPaste = AutoPasteGuard()
    /// The thin workspace adapter feeding it. Owned for its lifetime: it observes from
    /// launch, so an activation before the very first dictation is seen and ignored.
    private var activationObserver: AppActivationObserver?
    /// The prerequisite check: read at launch, re-read on focus and panel-open. It
    /// reports; it never gates the hotkey.
    private var preflight = PreflightReport.satisfied
    /// Set once the graceful-quit sweep is running, so a re-entrant terminate request
    /// falls straight through instead of starting a second sweep.
    private var isQuitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Warm the microphone grant so the first hotkey recording is not lost to a
        // pending prompt. Harmless if already decided.
        AVCaptureDevice.requestAccess(for: .audio) { _ in }

        let store = makeStore()
        self.store = store

        // Boot recovery: any item left mid-pipeline by a crash/quit is stuck on a
        // fresh process, so mark it failed/interrupted (ADR-0006).
        do {
            let recovered = try store.recoverOrphans()
            if !recovered.isEmpty { log.info("recovered \(recovered.count) orphaned item(s) on boot") }
        } catch {
            log.error("boot recovery failed: \(String(describing: error))")
        }

        // After recovery, never before: an item the crash left in flight is stuck, and
        // sweeping it while it still reads as live would leave it behind forever.
        sweepExpiredDictations()

        let menubar = MenubarController()
        // Panel-open is one of preflight's two re-check moments: the panel is where
        // the failures are read, so it must not show a stale one. It is also when the
        // dictation list is about to be read, so the sweep rides the same moment.
        menubar.onPanelWillOpen = { [weak self] in
            self?.sweepExpiredDictations()
            self?.refreshPreflight()
        }
        menubar.viewModel.onOpenSettings = { InputMonitoring.openSettings() }
        menubar.viewModel.onOpenAccessibilitySettings = { Accessibility.requestGrant() }
        menubar.viewModel.onOpenMicrophoneSettings = { Microphone.openPrivacySettings() }
        menubar.viewModel.onOpenSoundSettings = { Microphone.openSoundSettings() }
        menubar.viewModel.onDownloadModel = { [weak self] in self?.downloadWhisperModel() }
        menubar.viewModel.onQuit = { NSApp.terminate(nil) }
        menubar.viewModel.onFilterChange = { [weak self] in self?.refresh() }
        menubar.viewModel.onCopy = { [weak self] id in self?.copyOutputText(of: id) }
        menubar.viewModel.onDelete = { [weak self] id in self?.deleteItem(id) }
        menubar.viewModel.onRetry = { [weak self] id in self?.pipelineController?.retry(id) }
        menubar.viewModel.onReprocess = { [weak self] id in self?.confirmReprocess(id) }
        menubar.viewModel.onStop = { [weak self] id in self?.pipelineController?.stop(id) }
        menubar.viewModel.onOpenFolder = { [weak self] id in self?.openFolder(of: id) }
        self.menubar = menubar

        // The ready signal: one notification per organized item, with a `Copiar` that
        // copies straight from the banner. Authorization is asked for at launch so the
        // first ready item is not lost to a pending prompt; a denial degrades to the
        // panel and never blocks the pipeline.
        let readyNotifier = ReadyNotifier()
        readyNotifier.onCopy = { [weak self] id in self?.copyOutputText(of: id) }
        readyNotifier.requestAuthorization()
        self.readyNotifier = readyNotifier

        // The unbounded parallel organization lane (ADR-0001, ADR-0006): drip-fed by
        // the transcription lane, it runs the two `claude` passes (`organizing` ->
        // `organized`). The prompts ship as bundled resources; if they cannot load
        // (a packaging error), organization is left unwired and transcribed items
        // rest at `transcribing` rather than failing every one on a missing prompt.
        let organizationLane = makeOrganizationLane(store: store)
        self.organizationLane = organizationLane

        // The single serial transcription lane (ADR-0006): items land `queued`, this
        // picks them up one at a time and writes the raw transcript, then hands the
        // item to the organization lane the instant its text exists.
        let lane = TranscriptionLane(
            store: store,
            transcriber: Transcriber(),
            onStateChange: { [weak self] in Task { @MainActor in self?.refresh() } },
            onTranscribed: { [weak organizationLane] id in
                Task { await organizationLane?.organize(id) }
            },
            // Dictation's delivery: the clipboard, then the paste at the cursor if the
            // guard is still armed and the grant still stands (#42, #43).
            onDictationReady: { [weak self] transcript in
                Task { @MainActor in self?.deliverDictation(transcript) }
            },
            // A dictation that produced no text at all. Nothing to paste and nothing on
            // the clipboard: the sound is the whole signal.
            onDictationUndelivered: { [weak self] in
                Task { @MainActor in self?.announceUndeliveredDictation() }
            })
        self.transcriptionLane = lane

        let coordinator = RecordingCoordinator(
            store: store, recorder: AudioRecorder(), encoder: AudioEncoder(),
            microphone: { Microphone.state })
        coordinator.onStateChange = { [weak self] in self?.refresh() }
        coordinator.onQueued = { [weak lane] id in Task { await lane?.enqueue(id) } }
        coordinator.onRecorderStartFailed = { [weak self] error in
            self?.log.error("recording could not start: \(String(describing: error))")
        }
        // An unusable microphone refused the recording (#45). Re-read preflight rather
        // than invent a surface for it: the same device query drives the same degraded
        // banner, so the glyph turns and the panel names the device problem — the way
        // every other prerequisite failure is told. No modal, and the hotkey still works.
        coordinator.onRecordingRefused = { [weak self] state in
            self?.log.error("recording refused; microphone is \(String(describing: state))")
            self?.refreshPreflight()
        }
        // A recording-stage death (#57). For a dictation it is the sound's first meaning:
        // the mode has no notification and no panel in view, so the sound is the only
        // signal a failure ever reaches the user by. A braindump is silent here — it has
        // the notification and the panel, so the asymmetry is about presence, not mode.
        coordinator.onRecordingFailed = { [weak self] mode in
            if mode == .dictation { self?.announceUndeliveredDictation() }
        }
        // A discard is silent to the user by design (#46) and was silent everywhere else
        // too, so a recording deleted by a wrong threshold left nothing to diagnose it
        // with (#67). This is that line. `notice`, not `error`: the overwhelmingly common
        // case is the accidental tap it exists to swallow.
        coordinator.onRecordingDiscarded = { [weak self] discard in
            // The speech numbers are absent when no window closed, and the line says so
            // rather than printing a floor nothing was compared against.
            let speech =
                discard.speech.map {
                    String(
                        format: "%.1f%% over a floor of %.5f", $0.loudFraction * 100,
                        $0.loudWindowFloor)
                } ?? "no window measured"
            self?.log.notice(
                """
                discarded a \(String(describing: discard.mode), privacy: .public) recording \
                (\(String(describing: discard.decision), privacy: .public)): \
                \(discard.duration, format: .fixed(precision: 2), privacy: .public) s, \
                \(discard.windows, privacy: .public) window(s), peak \
                \(discard.peak, format: .fixed(precision: 5), privacy: .public), \
                \(speech, privacy: .public)
                """)
        }
        self.coordinator = coordinator

        // The cross-cutting control of in-flight work (#22, ADR-0006): manual stop,
        // resume-from-stage retry, and the graceful quit. It routes each control to
        // whichever lane owns the item; its own state writes (a retry's re-entry, the
        // quit sweep) fire `onStateChange` so the menubar recomputes.
        let controller = PipelineController(
            store: store, recording: coordinator,
            transcription: lane, organization: organizationLane)
        controller.onStateChange = { [weak self] in self?.refresh() }
        self.pipelineController = controller

        let hotkeyMonitor = HotkeyMonitor(
            // The mic being open, not audio flowing (#63): the grammar has to know a
            // release has a recording to stop even while the device is still settling.
            isRecording: { [weak coordinator] in coordinator?.isCapturing ?? false },
            onGesture: { [weak self] gesture in
                // Arm before the gesture is carried out: the release *is* the arming
                // event, and from this instant any app activation means the user is no
                // longer looking at the field they dictated into. A hold that turns out
                // too short or silent leaves the guard armed with nothing coming, which
                // costs nothing — only a transcript ever reads it.
                if case .stop(.dictation) = gesture { self?.autoPaste.arm() }
                self?.coordinator?.handle(gesture)
            })
        self.hotkeyMonitor = hotkeyMonitor

        // Watch app activations from launch, so the guard is fed by a live observer
        // rather than one installed per dictation and racing the release.
        let activationObserver = AppActivationObserver()
        activationObserver.onActivate = { [weak self] in self?.autoPaste.appDidActivate() }
        activationObserver.start()
        self.activationObserver = activationObserver

        installHotkey()
        // The launch-time read, which also does the first `refresh()`.
        refreshPreflight()
    }

    /// Graceful quit that never blocks (ADR-0006). Defer termination just long enough
    /// for the controller to discard an in-progress recording and mark in-flight
    /// processing `cancelled` (durable store writes) and to send each
    /// subprocess SIGTERM — it does *not* wait for the processes to die, so the user is
    /// never blocked. A re-entrant request (or no controller yet) terminates at once.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller = pipelineController, !isQuitting else { return .terminateNow }
        isQuitting = true
        Task { @MainActor in
            await controller.quitGracefully()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyMonitor?.stop()
        activationObserver?.stop()
    }

    /// Focus is preflight's other re-check moment: the user leaves to install a binary
    /// or flip the Settings toggle and comes back, and the report must follow.
    ///
    /// The Input Monitoring grant is the one check that will not move here — it is a
    /// launch-time read, so a fresh grant needs a relaunch (ADR-0005) — but the retry
    /// is cheap and recovers if the monitor can now be installed after all.
    func applicationDidBecomeActive(_ notification: Notification) {
        if preflight.needsPermission { installHotkey() }
        refreshPreflight()
    }

    // MARK: - Wiring

    private func installHotkey() {
        let granted = hotkeyMonitor?.start() ?? false
        if !granted {
            // Prompts once iff no prior TCC decision; otherwise a no-op and the
            // menubar's Settings deep-link is the path.
            InputMonitoring.request()
        }
    }

    /// Re-read the prerequisites and push the result to the menubar. Cheap (five
    /// `stat`s, a `CGPreflightListenEventAccess()` and a device query), so it can ride
    /// the launch, focus and panel-open moments alike — and a refused recording.
    ///
    /// Nothing here gates recording: a prerequisite missing at capture time still
    /// records, and the item lands as a retryable `failed`/`missing_binary` from the
    /// lane that hits it. The microphone is the exception, and it does not gate from
    /// *here*: the coordinator runs its own query at the instant the key is pressed,
    /// because this report can be minutes stale by then.
    private func refreshPreflight() {
        preflight = Preflight.run(
            inputMonitoringGranted: InputMonitoring.isGranted,
            accessibilityGranted: Accessibility.isTrusted,
            microphone: Microphone.state)
        refresh()
    }

    /// Download the Whisper model — the one prerequisite preflight fixes — on the
    /// user's click. Long (~1.5 GB) and nothing waits on it: the panel shows it
    /// running, and the re-check afterwards is what clears the banner.
    ///
    /// A failure is told, not swallowed: the banner keeps the click and gains the
    /// reason, while the stderr tail behind it goes to the log. The report itself
    /// stays red either way, since only the cache can turn it green.
    private func downloadWhisperModel() {
        guard let menubar, !menubar.viewModel.isDownloadingModel else { return }
        menubar.viewModel.isDownloadingModel = true
        menubar.viewModel.modelDownloadFailure = nil
        Task { @MainActor [weak self] in
            // `as WhisperModelDownloadError` because a bare `catch` widens the typed
            // throw back to `any Error`, and the pt-BR line lives on the typed one.
            do {
                try await WhisperModelDownloader().download()
            } catch let error as WhisperModelDownloadError {
                self?.log.error("whisper model download failed: \(String(describing: error))")
                self?.menubar?.viewModel.modelDownloadFailure = error.message
            }
            self?.menubar?.viewModel.isDownloadingModel = false
            self?.refreshPreflight()
        }
    }

    /// Recompute both the glyph and the panel from the current item list and push
    /// them to the menubar. The single refresh path, fired after every state change.
    private func refresh() {
        let items = (try? store?.list()) ?? []
        let state = MenubarState.resolve(
            items: items,
            isRecording: coordinator?.isRecording ?? false,
            preflight: preflight)
        menubar?.update(state)

        let model = PanelModel.build(
            items: items,
            filter: menubar?.viewModel.filter ?? .all,
            now: Date(),
            outputText: { [weak self] id in
                guard let self, let store = self.store else { return nil }
                do {
                    return try store.outputText(for: id)
                } catch {
                    self.log.error(
                        "preview text unavailable for \(id, privacy: .public): \(String(describing: error))")
                    return nil
                }
            })
        menubar?.updatePanel(model, preflight: preflight)
    }

    /// Raise the ready notification for a just-organized item. Fired once per item by
    /// the organization lane, on reaching `organized`.
    ///
    /// An unreadable final text still notifies (on the fallback body): the read is the
    /// banner's preview, not its purpose, and losing the ready signal over it would
    /// leave the item silently done. `Copiar` re-reads the store at tap time.
    private func notifyReady(_ id: String) {
        guard let store, let readyNotifier else { return }
        let preview: String
        do {
            // nil means the item is no longer `organized` — deleted between the lane's
            // callback and this read. Then there is nothing left to announce.
            guard let text = try store.finalText(for: id) else { return }
            preview = text
        } catch {
            log.error(
                "ready notification has no preview text for \(id, privacy: .public): \(String(describing: error))")
            preview = ""
        }
        readyNotifier.notifyReady(id: id, finalText: preview)
    }

    /// Copy a settled item's output to the clipboard: the final pass-2 text of an
    /// organized braindump, or the raw transcript of a finished dictation (#44). Only
    /// the two happy-path terminals return text, so nothing partial is ever copyable.
    private func copyOutputText(of id: String) {
        guard let text = try? store?.outputText(for: id) else {
            log.error("copy requested for \(id, privacy: .public) with no output text")
            return
        }
        copyToClipboard(text)
    }

    /// Sweep the dictations past their seven-day window to the Trash (#44). Run at
    /// launch and on panel-open — the two moments the list is about to be read — rather
    /// than on a timer: the window is a week, so nothing turns on sweeping to the
    /// minute, and a timer would delete rows out from under an open panel.
    ///
    /// The wall clock is read here and nowhere below: `Retention` and the store's sweep
    /// both take the instant, which is what keeps the rule testable against a fixture.
    private func sweepExpiredDictations() {
        do {
            let swept = try store?.sweepExpiredDictations(at: Date()) ?? []
            if !swept.isEmpty { log.info("swept \(swept.count) expired dictation(s) to the Trash") }
        } catch {
            log.error("dictation sweep failed: \(String(describing: error))")
        }
    }

    /// Deliver a finished dictation: the clipboard first, then the paste at the cursor
    /// if it is still owed one.
    ///
    /// The order is load-bearing three times over. The clipboard is written **first**
    /// because it is both the paste's payload and its recovery net — every failure the
    /// paste has ends with `Cmd+V` getting the text back, so it must already be there
    /// even when nothing is posted. The trust query runs **immediately before** posting,
    /// not at launch, because the grant can be revoked in between. And the sound plays
    /// **after** the paste decision, never before.
    ///
    /// A withheld grant degrades and never kills: the item, the transcript and the
    /// clipboard all stand, only the auto-paste is lost, and re-reading preflight flips
    /// the banner that says so.
    private func deliverDictation(_ transcript: String) {
        copyToClipboard(transcript)
        let isTrusted = Accessibility.isTrusted
        switch autoPaste.transcriptReady(isTrusted: isTrusted) {
        case .paste: CursorPaste.post()
        case .sound: DictationSound.play()
        }
        // The banner is stale the moment the grant is: refresh only when it is missing,
        // so the common path stays a pure delivery. A grant restored mid-session is
        // picked up by the focus re-read, as every other prerequisite is.
        if !isTrusted { refreshPreflight() }
    }

    /// A dictation ended with no text to deliver — it died at the recording stage (a dead
    /// capture or a failed encode, #57), it failed in the lane, or its transcript could
    /// not be read back. Same sound, its other meaning: there is nothing to paste,
    /// nothing on the clipboard, and an empty field would otherwise be indistinguishable
    /// from the app having heard nothing at all.
    private func announceUndeliveredDictation() {
        DictationSound.play()
    }

    /// Put text on the general pasteboard, replacing whatever was there. The single
    /// clipboard write: the panel's copy and a finished dictation both land here.
    private func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Send an item to the macOS Trash, then refresh the panel.
    private func deleteItem(_ id: String) {
        do {
            try store?.delete(id)
        } catch {
            log.error("delete failed for \(id, privacy: .public): \(String(describing: error))")
        }
        refresh()
    }

    /// Re-run an item whole, from its audio (#24), after confirming.
    ///
    /// The confirmation is asked for the one reason a modal earns its place here: the
    /// click is not undoable. (Modals are otherwise ruled out for reporting a missing
    /// permission or prerequisite, which must degrade instead — that does not cover a
    /// destructive action, and this is the app's only one.) The current text is
    /// discarded the moment the item leaves `organized`, the re-run takes a
    /// transcription and two passes to produce a replacement, and that replacement can
    /// land wrong too — which is the whole reason the user is here.
    /// Delete needs no prompt because delete goes to the Trash; this has no Trash.
    ///
    /// Deferred one runloop turn because of where the click comes from: the panel is a
    /// `.transient` popover and this fires from a menu inside it, so at this instant the
    /// menu is still tracking and the popover is about to close on losing key. Running
    /// the modal here would nest it inside both. By the next turn both have unwound and
    /// the alert is the only thing on screen.
    private func confirmReprocess(_ id: String) {
        Task { @MainActor [weak self] in
            guard self?.confirmsReprocess() == true else { return }
            self?.pipelineController?.reprocess(id)
        }
    }

    /// Ask, and report whether the user said go. `activate` first: this is an
    /// `LSUIElement` accessory app, so without it the alert can open behind whatever
    /// the user was actually working in.
    private func confirmsReprocess() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Reprocessar esta gravação?"
        alert.informativeText =
            "A transcrição e a organização rodam de novo, a partir do áudio. O texto atual é "
            + "descartado e não volta, mesmo se o novo sair pior."
        alert.addButton(withTitle: "Reprocessar")
        alert.addButton(withTitle: "Cancelar")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Open an item's directory in Finder, so its artifacts are reachable when the
    /// panel's preview is not enough — a failed organization still has `transcript.txt`
    /// and `pass1.txt` on disk. Read-only: the store is never touched.
    private func openFolder(of id: String) {
        guard let url = try? store?.directoryURL(for: id) else {
            log.error("open folder requested for \(id, privacy: .public) with no directory")
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Build the organization lane, loading the two bundled prompts. If they cannot
    /// load — a build/packaging error, never expected at runtime — organization is
    /// disabled (nil): transcribed items rest at `transcribing` rather than every one
    /// failing on a missing prompt. It is not a preflight check: preflight is about the
    /// user's machine, and a bundled resource that did not ship is our bug, logged here.
    /// When wired, the lane advances `organizing` -> `organized` and raises the ready
    /// notification via `onOrganized`.
    private func makeOrganizationLane(store: ItemStore) -> OrganizationLane? {
        let prompts: Prompts
        do {
            prompts = try Prompts.bundled()
        } catch {
            log.error("organization disabled; prompts failed to load: \(String(describing: error))")
            return nil
        }
        return OrganizationLane(
            store: store,
            organizer: ClaudeOrganizer(prompts: prompts),
            onStateChange: { [weak self] in Task { @MainActor in self?.refresh() } },
            onOrganized: { [weak self] id in
                Task { @MainActor in self?.notifyReady(id) }
            })
    }

    private func makeStore() -> ItemStore {
        do {
            return ItemStore(root: try ItemStore.defaultRoot())
        } catch {
            // Application Support is unavailable: fall back to a temp root so the app
            // still runs (degraded), rather than crashing on launch.
            log.error("using a temp store root; Application Support unavailable: \(String(describing: error))")
            let fallback = FileManager.default.temporaryDirectory
                .appendingPathComponent("speech-logger", isDirectory: true)
                .appendingPathComponent("items", isDirectory: true)
            return ItemStore(root: fallback)
        }
    }
}
