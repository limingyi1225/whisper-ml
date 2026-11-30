import DictationKit
import AVFoundation
import AppKit
import CoreGraphics
import OSLog

private let log = Logger(subsystem: "com.mingyili.Whisper", category: "dictation")

struct TranscriptEntry: Identifiable, Hashable {
    let id = UUID()
    let text: String
    let date: Date
}

/// Wires the hotkey, the microphone, the Realtime session and the text output together.
@Observable
@MainActor
final class DictationController {
    static let shared = DictationController()

    enum Phase: Equatable {
        /// Waiting for the hotkey.
        case idle
        /// Key is down but the long-press threshold has not elapsed yet.
        case arming
        /// Actively capturing and streaming.
        case recording
        /// Key released; waiting for the tail of the transcript.
        case finalizing
        case error(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var level: Float = 0
    /// Transcript for the utterance in progress, for the HUD.
    private(set) var partialText: String = ""
    private(set) var history: [TranscriptEntry] = []
    private(set) var lastError: String?
    /// When the failure now on the pill happened, for as long as the pill is marking
    /// it. The *moment* rather than a flag, for the same reason as `settledAt`: the
    /// pill's gesture is a timeline, and two failures in a row with the same words
    /// have to start it twice.
    private(set) var lastErrorAt: Date?
    /// Whether that failure is one the user can do nothing about. Those get the
    /// gesture without the words — see `failureIsWordless`.
    private(set) var lastErrorIsWordless = false
    private(set) var isHotKeyActive = false
    /// True while the cleanup pass is running, as opposed to merely waiting for the
    /// tail of the transcript. From the outside the two look identical — nothing on
    /// screen moves during either — but cleanup is the one that takes a second or
    /// more and then rewrites what was already typed, so the HUD says which is which.
    private(set) var isPolishing = false
    /// When a cleaned-up sentence was delivered, for as long as the pill is marking
    /// the end of it. The *moment* rather than a flag: the mark animates from wherever
    /// the sweeping light had got to, which only the elapsed time since this can say.
    private(set) var settledAt: Date?

    /// The connection status as the UI shows it — the menu bar, Settings and the
    /// first-run guide all read this, and none of them reads the client's own status.
    ///
    /// Every answered sentence retires its relay session and opens a fresh one, because
    /// a Gemini SMART final is the transcript of the whole session (see README). So the
    /// client leaves `.ready` for a few hundred milliseconds after each sentence, and
    /// that is the connection doing its job. An icon that dims and grows a slash, or a
    /// row that turns orange, right as the text lands would say the opposite twenty
    /// times a minute. `.ready` is therefore held through a drop until the drop has
    /// lasted `connectionOutageRevealDelay`. An outage that is already showing is
    /// followed as it changes, and `.ready` comes back the moment it is true.
    private(set) var connectionStatus: RealtimeClient.Status = .disconnected
    @ObservationIgnored private var connectionOutageReveal: DispatchWorkItem?
    /// Longer than a reconnect that is going well (well under a second, plus the one
    /// second of backoff after a dropped socket), short enough that a real outage is
    /// on the icon before the next sentence would fail.
    static let connectionOutageRevealDelay: TimeInterval = 2

    /// Set while the first-run guide is showing its 试一下 step.
    ///
    /// Dictation normally refuses to start when Whisper itself is frontmost, because
    /// there is no other app to type into and saying so is the only useful answer. The
    /// guide asks the user to try dictating at its own window, so for that one step the
    /// same moment becomes a rehearsal instead: hotkey, microphone, connection and
    /// cleanup all run for real, and only the injection is left out — the guide shows
    /// the sentence itself. It is scoped to "Whisper is frontmost": speaking into any
    /// other app while the guide is open still types there, exactly as it always did.
    ///
    /// Observed, not ignored: the HUD's visibility depends on it, and the guide flips it
    /// from a view body that the HUD's own observer has to hear about.
    var isRehearsing = false

    @ObservationIgnored private let hotKey = HotKeyMonitor()
    @ObservationIgnored private let audio = AudioCapture()
    @ObservationIgnored private let client = RealtimeClient()
    @ObservationIgnored private let polisher = TranscriptPolisher()

    /// What we have actually typed into the target app this utterance.
    @ObservationIgnored private var injectedText = ""
    /// When live typing last posted a keystroke; see `liveKeystrokeMayStillBeInFlight`.
    @ObservationIgnored private var lastLiveKeystrokeUptime: TimeInterval?
    /// Exact AX identity disappeared after this utterance had already typed something.
    /// Retrying then could resume in another same-app control, so live typing stays off
    /// until the authoritative final reconciles the text already emitted.
    @ObservationIgnored private var liveInjectionSuppressed = false
    /// Frozen with `injectionAnchor`; see `pointerInputStayedUnchanged`.
    @ObservationIgnored private var injectionPointerEpoch: LiveInjectionInputEpoch?
    /// A cold Electron/WebView accessibility tree can publish no focused element for the
    /// first query after Whisper relaunches, then answer normally a moment later. Before
    /// this utterance has mutated anything, retry that optional evidence at a bounded
    /// cadence instead of permanently turning a transient `nil` into paste-only mode.
    @ObservationIgnored private var liveInjectionRetryNotBeforeUptime: TimeInterval?
    /// Recovery probes are deliberately scarce: a persistently opaque editor must not
    /// block the main actor on cross-process AX calls every 350 ms for a 120-second hold.
    @ObservationIgnored private var liveInjectionRecoveryAttempts = 0
    /// A field discovered after the utterance started is never trusted in the same main-
    /// actor turn. Holding it across the cooldown gives the event tap time to publish a
    /// click/key that happened during the blocking AX query, then lets a later partial
    /// prove that this exact element — rather than another field in the same app — stayed
    /// focused before any text is emitted.
    @ObservationIgnored private var pendingLiveInjectionTarget: TextInjectionTarget?
    /// The previous interim hypothesis, kept so that only the part two of them
    /// agree on is typed. See `stablePartialPrefix`.
    @ObservationIgnored private var previousPartialSnapshot = ""
    /// The deltas accumulated for the current utterance. Kept as a whole so leading
    /// whitespace normalization sees the beginning of the sentence on every update.
    @ObservationIgnored private var accumulatedPartial = ""
    @ObservationIgnored private var utteranceStart: Date?
    @ObservationIgnored private var maxDurationTimer: Timer?
    /// Bumped per utterance so a cleanup call that is still in flight when the user
    /// moves on cannot deliver its result into the next one.
    @ObservationIgnored private var utteranceGeneration = 0
    /// How much captured audio this utterance has handed to the transcriber, and
    /// whether any of it rose above digital silence. See `captureWasDigitalSilence`.
    @ObservationIgnored private var utteranceAudioBytes = 0
    @ObservationIgnored private var utteranceHeardSignal = false
    @ObservationIgnored private var polishTask: Task<Void, Never>?
    /// The raw transcript held while cleanup runs, so it can still be emitted if the
    /// user starts speaking again before cleanup finishes.
    @ObservationIgnored private var pendingRawText: String?
    /// Where the text went, captured when the key is released. Rewriting already-typed
    /// text is only safe if the caret is still there.
    @ObservationIgnored private var injectionAnchor: InjectionAnchor?
    /// Set once the caret has demonstrably moved away; nothing more is typed or
    /// rewritten for this utterance.
    @ObservationIgnored private var injectionAbandoned = false
    /// Whether this utterance is the guide's rehearsal, decided when it starts. Frozen
    /// per utterance rather than read from `isRehearsing` later: the guide can be
    /// finished while a sentence is still in flight, and that sentence must not
    /// suddenly acquire a target it never had.
    @ObservationIgnored private var utteranceIsRehearsal = false
    /// Set when a new dictation is waiting for the previous transcript to land.
    @ObservationIgnored private var startWhenSettled = false
    /// Dictations that were spoken and released before the previous one settled, in
    /// the order they were spoken. Audio is frozen at release because the pre-roll
    /// buffer is shared with whatever gesture comes next. Target/rehearsal identity is
    /// frozen earlier, when the long press becomes a confirmed dictation, because the
    /// guide or focused field may change while the user is still holding the key.
    private enum QueuedUtterance {
        case captured(
            audio: Data,
            anchor: InjectionAnchor?,
            target: TextInjectionTarget?,
            isRehearsal: Bool,
            interruptionNotice: String?
        )
        case failed(message: String)
    }
    @ObservationIgnored private var queuedUtterances: [QueuedUtterance] = []
    /// The target/rehearsal identity of the confirmed queued gesture currently being
    /// held. Never recaptured on key-up: a guide dismissal or same-app focus change
    /// during the hold must not retarget already-spoken audio.
    @ObservationIgnored private var queuedGestureIdentity: QueuedGestureIdentity?
    /// Non-nil when the queued gesture currently being spoken has already failed —
    /// the microphone died mid-capture, or Secure Event Input blocked capture from
    /// ever starting. Its audio is truncated or gone; the release must not enqueue
    /// it as audio, and the failure is surfaced with this message once the
    /// utterance in flight settles (the phase — and the HUD — belong to that
    /// utterance until then).
    @ObservationIgnored private var queuedGestureFailureMessage: String?
    /// A gesture can own speculative pre-roll while `phase` still describes the
    /// previous utterance. Track that ownership independently so an idle/error race
    /// cannot make `.cancelled` forget to stop the microphone.
    @ObservationIgnored private var gestureOwnsCapture = false
    /// Identifies the AudioCapture run owned by the current physical gesture. Failure
    /// callbacks cross threads; the id prevents a late callback from an old run from
    /// cancelling a rapidly-started new dictation.
    @ObservationIgnored private var gestureCaptureGeneration: UInt64?
    /// Output mode frozen per utterance. Reading `settings.typesWhileSpeaking` live
    /// would let a model switch mid-utterance flip the mode halfway through — deltas
    /// already typed, then the final text pasted again on top.
    @ObservationIgnored private var utteranceTypesWhileSpeaking = false
    /// Same route the Realtime socket uses for this utterance. The cleanup pass keeps
    /// this snapshot even if the user switches connection mode while speaking.
    @ObservationIgnored private var utteranceRoute: ServiceRoute?
    /// Guards the 3s auto-dismiss of an error banner, so a newer error is not
    /// dismissed early by the previous error's timer.
    @ObservationIgnored private var errorEpoch = 0
    /// Guards the settle blink the same way, so a fast second sentence does not have
    /// its confirmation cut short by the previous one's timer.
    @ObservationIgnored private var settleEpoch = 0
    /// The cleanup failure already shown. A blocked region or a dead key fails on
    /// every single sentence; telling the user once is information, telling them
    /// every time is noise. Cleared by the next successful cleanup.
    @ObservationIgnored private var reportedPolishNotice: String?
    @ObservationIgnored private var deferredStartTimer: Timer?
    @ObservationIgnored private var hotKeyHealthTimer: Timer?

    /// Identifies the app and input state we typed into, so a late rewrite can tell
    /// whether it is still addressing the same place.
    struct InjectionAnchor: Equatable {
        let processIdentifier: pid_t?
        let lastForeignInputAt: Date?
    }

    struct LiveInjectionInputEpoch: Equatable {
        let keyDown: UInt32
        let leftMouseDown: UInt32
        let rightMouseDown: UInt32
        let otherMouseDown: UInt32

        /// The half of this reading our own writes cannot move.
        ///
        /// Measured: a `CGEvent.post` to `.cghidEventTap` increments the keyDown counter
        /// in `.hidSystemState` as well as `.combinedSessionState` — five synthetic key
        /// pairs moved both by five — so no source state distinguishes our typing from
        /// the user's. A reading kept *across* our own injection is useless for keys,
        /// and only the pointer counters survive it: `TextInjector` posts keyboard
        /// events exclusively.
        ///
        /// Bracketing a single AX query is affected too, though nothing is typed inside
        /// one: the counter reports a key-down up to half a second late, so a keystroke
        /// posted before the bracket can land in it. `liveInjectionInputStayedUnchanged`
        /// allows for exactly those.
        var pointerOnly: LiveInjectionInputEpoch {
            LiveInjectionInputEpoch(
                keyDown: 0,
                leftMouseDown: leftMouseDown,
                rightMouseDown: rightMouseDown,
                otherMouseDown: otherMouseDown
            )
        }
    }

    /// Whether the user has physically clicked since this utterance froze its anchor.
    ///
    /// The anchor's own `lastForeignInputAt` comes from our event tap, which delivers on
    /// the main run loop — the same run loop this injection runs on. A click that landed
    /// a moment ago may not have been dequeued yet, so the anchor can still look clean
    /// while focus has already moved. The WindowServer counters are written by the
    /// system and answer that question without waiting for our tap.
    ///
    /// It has to be kept across partials to mean anything. Read and compared in the same
    /// breath it only ever covers the microseconds between two adjacent lines, which is
    /// the shape the per-query bracket needs and no protection at all for a click
    /// between one hypothesis and the next — a window that stays open for roughly the
    /// 700 ms of deltas that arrive after the key is released.
    static func pointerInputStayedUnchanged(
        since frozen: LiveInjectionInputEpoch?,
        now current: LiveInjectionInputEpoch
    ) -> Bool {
        guard let frozen else { return true }
        return frozen.pointerOnly == current.pointerOnly
    }

    /// The last look before a backspace goes out, and the only one taken after every
    /// blocking call above it has returned.
    ///
    /// An AX query can block for its full 200 ms messaging timeout, and a click or a key
    /// that lands inside that wait is invisible to any verdict taken before it. Both
    /// destructive paths used to decide on evidence gathered before their final AX call:
    /// the interim revision computed `hardwareInputUnchanged` above a guard that then
    /// made another AX call inside an autoclosure, and the final rewrite re-read the
    /// document but never the input.
    ///
    /// Nothing this app posts happens between the two readings, so unlike the epoch kept
    /// across an utterance this one can compare the keyboard counters too — which is
    /// what catches a ⇥ or ⌘F moving focus inside the target app during the wait.
    static func destructiveWriteStillAuthorized(
        anchorUnchanged: Bool,
        inputSinceAXWorkUnchanged: Bool,
        pointerSinceUtteranceUnchanged: Bool
    ) -> Bool {
        anchorUnchanged && inputSinceAXWorkUnchanged && pointerSinceUtteranceUnchanged
    }

    struct QueuedGestureIdentity {
        let anchor: InjectionAnchor?
        let target: TextInjectionTarget?
        let isRehearsal: Bool
    }

    enum RecordingStart {
        /// A long press that became confirmed without waiting behind another utterance.
        case freshGesture
        /// A confirmed queued long press whose identity and pre-roll already belong to it.
        case promoteCapturedPrefix(QueuedGestureIdentity)
    }

    /// What remains of a held gesture when the utterance ahead of it settles.
    ///
    /// `promoteCapturedPrefix` is deliberately distinct from a fresh start: the long
    /// press was already confirmed, its target/rehearsal identity was already frozen,
    /// and the microphone has already captured the beginning of the sentence into
    /// pre-roll. The transition must consume all three together instead of looking at
    /// the now-current guide/focus state. An active gesture without a frozen identity
    /// is only an ordinary press still waiting to cross the long-press threshold.
    enum DeferredGestureDisposition {
        case inactive
        case awaitingLongPress
        case startRecording(RecordingStart)
    }

    /// Exact AX element and selection captured for the utterance. PID-level identity is
    /// not enough: two fields in one app share it, and asynchronous deltas/final text may
    /// arrive after focus moves between them. Every synthetic write proves this snapshot
    /// is still current; unavailable AX state fails closed to the clipboard.
    @ObservationIgnored private var injectionTarget: TextInjectionTarget?

    /// A recording can be cut short because Accessibility/Secure Event Input makes the
    /// hotkey monitor disappear. The audio captured so far is still finalized; this
    /// notice is shown afterwards so the truncation is not mistaken for a successful
    /// full-length sentence.
    @ObservationIgnored private var captureInterruptionNotice: String?

    /// Hard stop so a stuck key cannot stream forever.
    private let maxUtteranceDuration: TimeInterval = 120

    private var settings: AppSettings { AppSettings.shared }

    private init() {
        audio.onChunk = { [weak self] data in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.forwardCapturedAudio(data) }
            }
        }
        audio.onLevel = { [weak self] level in
            MainActor.assumeIsolated { self?.level = level }
        }
        // Async on purpose: `beginPreroll` can fail synchronously from inside
        // `beginRecording`, and handling the failure re-entrantly would interleave
        // with the state it is still setting up.
        audio.onCaptureFailure = { [weak self] generation in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleCaptureFailure(generation: generation)
                }
            }
        }

        hotKey.onEvent = { [weak self] event in
            self?.handleHotKey(event)
        }

        client.onPartialSnapshot = { [weak self] snapshot in
            self?.handlePartialSnapshot(snapshot)
        }
        client.onCompleted = { [weak self] transcript in
            self?.handleCompleted(transcript)
        }
        client.onFailure = { [weak self] message in
            self?.handleFailure(message)
        }
        observeConnectionStatus()
    }

    // MARK: - Connection status as shown

    /// Whether a change of the client's status goes on screen at once. Only a drop
    /// out of `.ready` is held back. Everything else is immediate — in particular
    /// 连接中 → 连接失败 in the guide, where someone is waiting to learn whether the
    /// token they just pasted works.
    static func connectionStatusShowsImmediately(
        _ status: RealtimeClient.Status,
        shown: RealtimeClient.Status
    ) -> Bool {
        status.isReady || !shown.isReady
    }

    private func observeConnectionStatus() {
        connectionStatusChanged()
        withObservationTracking {
            _ = client.status
        } onChange: { [weak self] in
            // `onChange` runs before the new value is stored; read it on the next turn.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.observeConnectionStatus() }
            }
        }
    }

    private func connectionStatusChanged() {
        let status = client.status
        if Self.connectionStatusShowsImmediately(status, shown: connectionStatus) {
            connectionOutageReveal?.cancel()
            connectionOutageReveal = nil
            if connectionStatus != status { connectionStatus = status }
            return
        }
        // Ready on screen, not ready underneath: one clock per drop, however many
        // states the client passes through on its way back.
        guard connectionOutageReveal == nil else { return }
        let reveal = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.connectionOutageReveal = nil
                let status = self.client.status
                if self.connectionStatus != status { self.connectionStatus = status }
            }
        }
        connectionOutageReveal = reveal
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.connectionOutageRevealDelay,
            execute: reveal
        )
    }

    // MARK: - Lifecycle

    func start() {
        startHotKeyHealthMonitor()
        refreshHotKeyHealth()
        client.connectIfNeeded()
    }

    private func startHotKeyHealthMonitor() {
        hotKeyHealthTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshHotKeyHealth()
            }
        }
        hotKeyHealthTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshHotKeyHealth() {
        guard Permissions.hasAccessibility else {
            hotKey.stop(cancellationCause: .monitoringLost(
                "辅助功能权限中断，录音已提前结束"
            ))
            isHotKeyActive = false
            return
        }
        guard !Permissions.isSecureInputEnabled else {
            hotKey.stop(cancellationCause: .monitoringLost(
                "安全输入已开启，录音已提前结束"
            ))
            isHotKeyActive = false
            return
        }
        if !hotKey.isOperational {
            hotKey.stop(cancellationCause: .monitoringLost(
                "热键监听中断，录音已提前结束"
            ))
            isHotKeyActive = hotKey.start()
        } else {
            isHotKeyActive = true
        }
    }

    /// Whether an utterance with this target is the guide's rehearsal.
    ///
    /// Both halves are load-bearing. Without a target there is nowhere to type, but that
    /// alone must never mean "throw the sentence away": outside the guide it is the
    /// clipboard-fallback case, where the user spoke into an app and then switched away
    /// before the transcript came back. Only the guide asking for a rehearsal turns a
    /// missing target into a sentence nobody was ever going to receive.
    static func isRehearsal(hasTarget: Bool, isRehearsing: Bool) -> Bool {
        !hasTarget && isRehearsing
    }

    /// Release consumes the identity frozen when the long press was confirmed. This
    /// intentionally takes no live guide/focus input, so a UI transition during the
    /// hold cannot turn a rehearsal into a real injection (or retarget real speech).
    static func rehearsalAtQueuedRelease(_ identity: QueuedGestureIdentity) -> Bool {
        identity.isRehearsal
    }

    /// Live deltas intentionally depend on ordered input/focus evidence, not an
    /// immediate caret acknowledgement: CGEvent.post is asynchronous, so the target
    /// app may still report the pre-delta caret when the next network delta arrives.
    static func canContinueLiveInjection(
        anchorUnchanged: Bool,
        exactElementFocused: Bool?
    ) -> Bool {
        // `nil` is the system naming nothing, not a statement that focus moved. Whole
        // classes of editors — WeChat's message box among them — never publish a
        // system-wide focused element, and failing closed on that silence disabled live
        // typing in them entirely. The anchor is the guard that actually tracks focus:
        // it carries the frontmost PID and the timestamp of the last foreign key or
        // click, so every way the user moves focus themselves is already caught here.
        anchorUnchanged && exactElementFocused != false
    }

    enum LiveInjectionFieldDisposition: Equatable {
        case continueTyping
        case deferToFinalPaste
        case abandonTarget
    }

    /// Silence and a downgraded verdict both arrive here as `nil`, and they are not the
    /// same claim. A control that never publishes identity is not evidence of anything,
    /// and treating that as refusal cost live typing in every opaque editor — WeChat's
    /// message box among them. A control that *did* answer, and whose answer the caller
    /// then softened — an explicit mismatch it declined to trust, or a candidate found
    /// this turn that has not been confirmed yet — is a real open question, and waiting
    /// for the next partial costs only latency. `identityAwaitingConfirmation` is how
    /// the caller says which one it is.
    ///
    /// The residual risk the silent case accepts is the one `canContinueLiveInjection`
    /// documents: an app that moves focus between its own controls with no key and no
    /// click. Nothing else reaches here with the anchor still unchanged.
    static func liveInjectionFieldDisposition(
        anchorUnchanged: Bool,
        exactElementFocused: Bool?,
        identityAwaitingConfirmation: Bool
    ) -> LiveInjectionFieldDisposition {
        guard anchorUnchanged else { return .abandonTarget }
        guard let exactElementFocused else {
            return identityAwaitingConfirmation ? .deferToFinalPaste : .continueTyping
        }
        return exactElementFocused ? .continueTyping : .abandonTarget
    }

    /// Whether an inconclusive exact-field read may be retried for this utterance now.
    ///
    /// Recovery is intentionally narrower than ordinary live injection: it exists only
    /// while no synthetic mutation has happened and the frozen app/input anchor still
    /// agrees. Once either changes, a newly captured field could be a different control
    /// and positive evidence about *that* control would not prove ownership of the one
    /// where the user began speaking.
    static func shouldRetryLiveInjectionEvidence(
        hasLiveMutation: Bool,
        anchorUnchanged: Bool,
        nowUptime: TimeInterval,
        retryNotBeforeUptime: TimeInterval?,
        recoveryAttempts: Int
    ) -> Bool {
        guard !hasLiveMutation,
              anchorUnchanged,
              recoveryAttempts < maximumLiveInjectionRecoveryAttempts else {
            return false
        }
        return retryNotBeforeUptime.map { nowUptime >= $0 } ?? true
    }

    private static let liveInjectionRetryInterval: TimeInterval = 0.35
    static let maximumLiveInjectionRecoveryAttempts = 3

    static func liveInjectionRetryDeadline(afterProbeAt uptime: TimeInterval) -> TimeInterval {
        uptime + liveInjectionRetryInterval
    }

    /// How long a keystroke this app posted may still be on its way into the target.
    static let liveKeystrokeSettleWindow: TimeInterval = 0.3
    /// Each poll is three cross-process AX reads against the app being waited on, on the
    /// thread that is trying to take the keystroke in. The shortest gap at which a proof
    /// has been seen to pass is 30 ms, so asking more often than this only adds load.
    private static let liveKeystrokeSettlePollInterval: TimeInterval = 0.025

    /// Whether a document that disagrees with what we typed may simply not have caught
    /// up yet.
    ///
    /// Posting a keystroke is not the target receiving it. Every ownership proof asks
    /// the document where its caret is, and a document asked too soon answers with the
    /// caret one keystroke behind — which reads exactly like a caret the user moved.
    /// Measured (2026-11-22, Claude desktop, Soniox): 23 proofs in one sentence passed,
    /// each at least 30 ms after the keystroke before it; the final arrived 9.8 ms after
    /// the last one, its proof failed, and the closing five characters went to the
    /// clipboard instead of the field. Nothing had moved: no click, no key, same app.
    ///
    /// The slower providers hid this, because their final takes 300–500 ms and no
    /// keystroke is that young by then. Soniox finishes in under 100 ms.
    ///
    /// Inside the window a "no" is therefore not yet evidence, and the caller asks again
    /// rather than acting on it. Outside it the answer stands.
    static func liveKeystrokeMayStillBeInFlight(
        postedAtUptime: TimeInterval?,
        nowUptime: TimeInterval
    ) -> Bool {
        guard let postedAtUptime else { return false }
        let age = nowUptime - postedAtUptime
        return age >= 0 && age < liveKeystrokeSettleWindow
    }

    /// Whether a "that is not the field" answer should be asked again rather than obeyed.
    ///
    /// `focusedElementMatches` answering `false` normally ends live typing for the
    /// sentence, and the final then goes to the clipboard. But an app rebuilds its
    /// accessibility tree around text just typed into it, and for a moment the focused
    /// element is a fresh proxy for the same field. Measured (2026-11-22, Claude
    /// desktop): 33 ms after the first character went into an empty composer the answer
    /// was `false`, with no click, no key and the same app in front — one character
    /// typed, the other twenty-nine never were, and all thirty went to the clipboard.
    ///
    /// Only while a keystroke of ours can still be causing it. With nothing typed there
    /// is no such cause and `focusMismatchMayDeferToFinalPaste` already covers that case;
    /// past the window the answer is taken at its word, as before.
    static func fieldIdentityMismatchMayBeUnsettled(
        exactElementFocused: Bool?,
        hasLiveMutation: Bool,
        keystrokeMayStillBeInFlight: Bool
    ) -> Bool {
        exactElementFocused == false && hasLiveMutation && keystrokeMayStillBeInFlight
    }

    static func shouldConfirmStagedLiveInjectionTarget(
        hasStagedTarget: Bool,
        hasLiveMutation: Bool,
        anchorUnchanged: Bool,
        nowUptime: TimeInterval,
        retryNotBeforeUptime: TimeInterval?
    ) -> Bool {
        hasStagedTarget
            && !hasLiveMutation
            && anchorUnchanged
            && (retryNotBeforeUptime.map { nowUptime >= $0 } ?? true)
    }

    static func mayAdoptRecoveredLiveInjectionTarget(
        wasStagedBeforeCurrentProbe: Bool,
        anchorUnchanged: Bool,
        exactElementFocused: Bool?
    ) -> Bool {
        wasStagedBeforeCurrentProbe && anchorUnchanged && exactElementFocused == true
    }

    /// Whether the system input counters say nobody touched anything between two reads.
    ///
    /// The pointer counters have to be identical: this app never posts a click. The
    /// key counter may have moved by as many key-downs as this app posted recently
    /// enough that the counter can still be catching up on them — see
    /// `TextInjector.ownKeyDownReportingWindow`. Comparing it exactly called our own
    /// typing the user's: on 2026-11-29 21:06 it went 16256 → 16257 across a 2 ms AX
    /// query, 172 ms after the fifth character was posted, with no key pressed and no
    /// click, and the sentence went to the clipboard. Three of the 58 sentences in that
    /// week's diagnostics ended that way, each with the counter up by exactly the number
    /// of keystrokes this app had posted.
    ///
    /// Movement beyond that allowance is still somebody typing. A real key that hides
    /// inside it is caught where it was always going to be caught: the event tap sets
    /// `lastForeignInputAt` on its next turn and the anchor comparison stops the write.
    static func liveInjectionInputStayedUnchanged(
        before: LiveInjectionInputEpoch,
        after: LiveInjectionInputEpoch,
        ownKeyDownsPossiblyUnreported: Int = 0
    ) -> Bool {
        before.pointerOnly == after.pointerOnly
            && after.keyDown &- before.keyDown <= UInt32(max(0, ownKeyDownsPossiblyUnreported))
    }

    /// The same question, asked of the counters as they stand now.
    private static func liveInjectionInputStayedUnchanged(
        since before: LiveInjectionInputEpoch
    ) -> Bool {
        liveInjectionInputStayedUnchanged(
            before: before,
            after: currentLiveInjectionInputEpoch(),
            ownKeyDownsPossiblyUnreported: TextInjector.ownKeyDownsPossiblyUnreported()
        )
    }

    /// Whether an element-identity mismatch may stop live typing without also
    /// forfeiting the final paste.
    ///
    /// `focusedElementMatches` documents its own `false` as weak evidence: apps rebuild
    /// their accessibility tree around text just typed into them, so a `CFEqual`
    /// mismatch names a fresh proxy for the same field at least as often as it names a
    /// real focus move. Before any synthetic text exists, with the app anchor and the
    /// WindowServer input counters both unmoved, nothing says the user went anywhere.
    ///
    /// Abandoning the utterance here does not merely stop typing: it also revokes the
    /// final delivery, and the sentence lands on the clipboard for the user to paste by
    /// hand — while `TextInjector.paste`, which deliberately compares only the app,
    /// would have delivered it. Give up the identity-dependent half only.
    static func focusMismatchMayDeferToFinalPaste(
        hasLiveMutation: Bool,
        anchorUnchanged: Bool,
        inputEpochUnchanged: Bool,
        exactElementFocused: Bool?
    ) -> Bool {
        !hasLiveMutation
            && anchorUnchanged
            && inputEpochUnchanged
            && exactElementFocused == false
    }

    private static func currentLiveInjectionInputEpoch() -> LiveInjectionInputEpoch {
        let state = CGEventSourceStateID.combinedSessionState
        return LiveInjectionInputEpoch(
            keyDown: CGEventSource.counterForEventType(state, eventType: .keyDown),
            leftMouseDown: CGEventSource.counterForEventType(state, eventType: .leftMouseDown),
            rightMouseDown: CGEventSource.counterForEventType(state, eventType: .rightMouseDown),
            otherMouseDown: CGEventSource.counterForEventType(state, eventType: .otherMouseDown)
        )
    }

    /// Whether the destructive half of a cleanup rewrite may post its backspaces.
    ///
    /// Backspace is destructive, so a control that *can* answer must answer positively:
    /// an app that transformed our keystrokes (smart quotes, autocorrect, IME
    /// composition) would otherwise have its own text eaten by a backspace count
    /// computed from ours.
    ///
    /// A control that publishes no text range at all answers `nil`, and refusing on that
    /// does not protect anything — it strands the corrected sentence on the clipboard
    /// while leaving the uncorrected live text on screen, which is what the whole
    /// feature looks like when it is broken. There the anchor and the element term are
    /// the protection, and `nil` from the element term is silence, not denial. The
    /// deletion is bounded either way: the count never exceeds what this utterance
    /// itself typed.
    ///
    /// The element term is an autoclosure because obtaining it costs a blocking
    /// cross-process AX message on the main run loop, and whenever the text answered at
    /// all it cannot change the outcome.
    static func rewriteMayDelete(
        typedTextStillBeforeCaret: Bool?,
        sameElementStillFocused: @autoclosure () -> Bool?
    ) -> Bool {
        if let typedTextStillBeforeCaret { return typedTextStillBeforeCaret }
        return sameElementStillFocused() != false
    }

    /// The re-read taken immediately before the destructive key events.
    ///
    /// A control that answered the first time must answer positively again: a timeout
    /// there is uncertainty, not permission to act on a proof that may already be stale.
    /// A control that answered nothing both times was never going to, and falls back to
    /// the same element term `rewriteMayDelete` uses — otherwise the opaque case would
    /// pass the first guard and fail this one, which is no different from refusing it.
    static func rewriteMayStillDelete(
        firstTextProof: Bool?,
        recheckedTextProof: Bool?,
        sameElementStillFocused: @autoclosure () -> Bool?
    ) -> Bool {
        if firstTextProof == nil, recheckedTextProof == nil {
            return sameElementStillFocused() != false
        }
        return firstTextProof == true && recheckedTextProof == true
    }

    /// Whether the document authorizes an interim revision's backspaces. The caller
    /// applies the app anchor and the WindowServer input counters on top of this.
    ///
    /// A field that publishes a text range must prove twice that the complete text we
    /// believe we typed is still immediately before the caret: `false` catches an app
    /// that transformed our keystrokes, and a synthetic write that only partly landed.
    ///
    /// A field that publishes no range cannot answer, and refusing it is not the
    /// conservative choice it looks like. The same utterance's final reconciliation
    /// already deletes in that field without a range proof, and this delete is the safer
    /// of the two: it is capped at `maxLiveRevisionCharacters` where the final's is
    /// bounded only by the whole utterance. Refusing here only froze the visible text
    /// mid-sentence and moved the identical risk to release.
    ///
    /// What such a field can still offer is its identity, and that is what decides it —
    /// the same fallback `rewriteMayDelete` uses, and the reason the test is the *range*
    /// rather than the target. A target can exist with `selection == nil`: Electron and
    /// WebView controls publish an element and no range, and reading them as
    /// range-publishing left them failing both text proofs and freezing exactly as
    /// WeChat did. `nil` from the element term is the fully opaque case, where nothing
    /// was captured at all; `false` is the system naming another element, and refuses.
    static func interimRevisionMayDelete(
        fieldPublishesTextRange: Bool,
        firstOwnershipProof: Bool,
        recheckedOwnershipProof: Bool,
        sameElementStillFocused: @autoclosure () -> Bool?
    ) -> Bool {
        guard fieldPublishesTextRange else { return sameElementStillFocused() != false }
        return firstOwnershipProof && recheckedOwnershipProof
    }

    /// A field that can be proven must prove itself before a final suffix: focus can
    /// move between two controls in one process without producing a foreign input
    /// event, and `false` here names exactly that.
    ///
    /// `nil` means no field was ever captured, because the target publishes no
    /// system-wide focused element. Refusing there sends a sentence the app would have
    /// accepted to the clipboard instead, for the same silence that already permitted
    /// the live typing this suffix completes.
    static func finalAdditionMayType(originalFieldOwnershipProof: Bool?) -> Bool {
        originalFieldOwnershipProof != false
    }

    /// Ownership, not the previous utterance's presentation phase, decides whether a
    /// monitoring loss must preserve a queued recording. In particular `handleFailure`
    /// moves the HUD to `.error` for 1.2 s while this gesture is still capturing.
    static func shouldPreserveInterruptedQueuedGesture(
        phase _: Phase,
        startWhenSettled: Bool,
        gestureOwnsCapture: Bool,
        hasFrozenIdentity: Bool
    ) -> Bool {
        startWhenSettled && gestureOwnsCapture && hasFrozenIdentity
    }

    static func deferredGestureDisposition(
        isGestureActive: Bool,
        frozenIdentity: QueuedGestureIdentity?
    ) -> DeferredGestureDisposition {
        guard isGestureActive else { return .inactive }
        guard let frozenIdentity else { return .awaitingLongPress }
        return .startRecording(.promoteCapturedPrefix(frozenIdentity))
    }

    /// Resolves where a recording belongs. `captureFresh` is lazy by contract: a
    /// promoted queued gesture must not even ask AX or the guide for their current state.
    static func recordingIdentity(
        for start: RecordingStart,
        captureFresh: () -> QueuedGestureIdentity
    ) -> QueuedGestureIdentity {
        switch start {
        case .freshGesture:
            return captureFresh()
        case .promoteCapturedPrefix(let frozenIdentity):
            return frozenIdentity
        }
    }

    private func captureCurrentGestureIdentity() -> QueuedGestureIdentity {
        let anchor = currentAnchor()
        let target = anchor?.processIdentifier.flatMap {
            TextInjector.captureTarget(expectedPID: $0)
        }
        return QueuedGestureIdentity(
            anchor: anchor,
            target: target,
            isRehearsal: Self.isRehearsal(
                hasTarget: anchor != nil,
                isRehearsing: isRehearsing
            )
        )
    }

    private func freezeQueuedGestureIdentity() {
        guard queuedGestureIdentity == nil else { return }
        queuedGestureIdentity = captureCurrentGestureIdentity()
    }

    /// Gathers the three terms `destructiveWriteStillAuthorized` weighs. Every read here
    /// is cheap: counters and the frontmost app, no cross-process AX messaging.
    private func destructiveWriteIsStillAuthorized(
        epochBeforeAXWork: LiveInjectionInputEpoch
    ) -> Bool {
        // Read the anchor first and the system counters last. If input lands between the
        // two cheap reads, the independent counter is the one most likely to see it.
        let anchorUnchanged = injectionAnchor != nil && injectionAnchor == currentAnchor()
        let now = Self.currentLiveInjectionInputEpoch()
        return Self.destructiveWriteStillAuthorized(
            anchorUnchanged: anchorUnchanged,
            inputSinceAXWorkUnchanged: Self.liveInjectionInputStayedUnchanged(
                before: epochBeforeAXWork,
                after: now,
                ownKeyDownsPossiblyUnreported: TextInjector.ownKeyDownsPossiblyUnreported()
            ),
            pointerSinceUtteranceUnchanged: Self.pointerInputStayedUnchanged(
                since: injectionPointerEpoch,
                now: now
            )
        )
    }

    /// Snapshot of where synthetic text is currently going.
    private func currentAnchor() -> InjectionAnchor? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        return InjectionAnchor(
            processIdentifier: frontmost.processIdentifier,
            lastForeignInputAt: hotKey.lastForeignInputAt
        )
    }

    private func beginDiagnostics(queued: Bool) {
        let pid = injectionAnchor?.processIdentifier
        let app = pid.flatMap { NSRunningApplication(processIdentifier: $0) }
        DictationDiagnostics.begin(fields: [
            "targetPID": pid.map { String($0) } ?? "unknown",
            "targetApp": app?.bundleIdentifier ?? "unknown",
            "queued": String(queued),
            "liveTyping": String(utteranceTypesWhileSpeaking)
        ])
        trace("initial_input_state")
    }

    /// Reuses state we already have. Extra synchronous AX probes here would change
    /// the timing of the very delete/type race these diagnostics are investigating.
    private func trace(_ event: String, texts: [String: String] = [:], fields: [String: String] = [:]) {
        guard DictationDiagnostics.isRecording else { return }
        var values = fields
        values["phase"] = phase == .recording ? "recording" : phase == .finalizing ? "finalizing" : "other"
        values["generation"] = String(utteranceGeneration)
        values["frontmostPID"] = NSWorkspace.shared.frontmostApplication.map { String($0.processIdentifier) } ?? "unknown"
        values["hasFieldIdentity"] = String(injectionTarget != nil)
        values["originalSelectionLocation"] = injectionTarget?.selection.map { String($0.location) } ?? "unknown"
        values["originalSelectionLength"] = injectionTarget?.selection.map { String($0.length) } ?? "unknown"
        values["abandoned"] = String(injectionAbandoned)
        values["liveSuppressed"] = String(liveInjectionSuppressed)
        values["lastForeignInputAt"] = hotKey.lastForeignInputAt.map { String($0.timeIntervalSince1970) } ?? "none"
        let counters = Self.currentLiveInjectionInputEpoch()
        values["keyDownCounter"] = String(counters.keyDown)
        values["leftClickCounter"] = String(counters.leftMouseDown)
        values["rightClickCounter"] = String(counters.rightMouseDown)
        values["otherClickCounter"] = String(counters.otherMouseDown)
        // Beside the key counter, so a jump in it can be read as ours or the user's.
        values["ownKeyDownsRecent"] = String(TextInjector.ownKeyDownsPossiblyUnreported())
        DictationDiagnostics.record(event, texts: texts, fields: values)
    }

    /// Called after the user grants Accessibility, or changes the trigger key.
    func restartHotKey() {
        hotKey.stop(cancellationCause: .monitoringLost(
            "热键设置发生变化，录音已提前结束"
        ))
        refreshHotKeyHealth()
    }

    /// Called after the API key, model or prompt changes.
    func reconnect() {
        client.reconnectNow()
    }

    /// A WebSocket that crossed system sleep is not trusted even if Foundation still
    /// reports it as open. Replacing it on wake prevents the first later dictation from
    /// being the liveness probe. `reconnectNow` already defers safely at an utterance
    /// boundary if the machine somehow wakes while one is active.
    func systemDidWake() {
        client.reconnectNow()
    }

    // MARK: - Hotkey

    private func handleHotKey(_ event: HotKeyMonitor.Event) {
        switch event {
        case .armed:
            // Also armed while still finalizing: cleanup takes ~1.5s, which is easily
            // short enough for the user to start their next sentence before it lands.
            // Start capturing so nothing is lost, but leave the phase alone — this
            // press may yet turn out to be an ordinary ⌘C.
            guard phase == .idle || isErrorPhase || phase == .finalizing else {
                // Silent until now, and this is the gate a wedged trigger key dies at:
                // the press is delivered, dropped here, and nothing anywhere says so.
                log.warning("armed ignored in phase \(String(describing: self.phase), privacy: .public)")
                return
            }
            // The user is about to speak *here* — move the pill to whichever screen
            // they are on. This event is the one signal that also covers queued
            // gestures, which never pass through `.arming`.
            RecordingHUDController.shared.reposition()
            guard !Permissions.isSecureInputEnabled else {
                gestureOwnsCapture = false
                let message = "当前输入框启用了安全输入，无法听写"
                if phase == .finalizing || startWhenSettled {
                    // The phase (and HUD) belong to the utterance in flight, and no
                    // capture ever starts for this gesture. Mark it as a failed
                    // outcome so the queue surfaces the real reason in FIFO order —
                    // admitting it as audio would freeze an empty buffer, commit
                    // zero bytes, and misreport the sentence as "录音太短".
                    queuedGestureFailureMessage = message
                } else {
                    showError(message)
                }
                return
            }
            // While a queue is draining, the phase (and the HUD) belong to the
            // utterance in flight — overwriting its `.error` with `.arming` here
            // would strand `.arming` on screen until the queue settles, because
            // `.longPressBegan` joins the queue without ever touching the phase.
            if phase != .finalizing, !startWhenSettled {
                phase = .arming
                lastError = nil
            }
            gestureOwnsCapture = true
            queuedGestureFailureMessage = nil
            queuedGestureIdentity = nil
            if startWhenSettled {
                audio.setPrerollCapacity(seconds: queuedPrerollCapacitySeconds)
            }
            // Capture from the instant the key goes down so the first syllable is
            // never clipped; the audio is discarded if this turns out to be a tap.
            gestureCaptureGeneration = audio.beginPreroll()

        case .longPressBegan:
            // Now we know it is dictation and not a shortcut.
            if startWhenSettled {
                // A queue is already waiting on the previous utterance (the phase
                // may meanwhile be showing that utterance's error). This press has
                // been buffering since `.armed`; freeze its identity now, not when
                // the key eventually comes up.
                //
                // Logged because this is the other way the key goes quiet: if the
                // utterance being waited on never settles, every later press lands
                // here and returns, and the app looks deaf with nothing to show why.
                log.info("long press queued behind an unsettled utterance")
                freezeQueuedGestureIdentity()
                return
            }
            if phase == .finalizing {
                if pendingRawText != nil {
                    // The transcript is in hand and only cleanup is outstanding —
                    // emit the un-cleaned text now rather than making the user wait.
                    settleImmediately()
                } else {
                    // The transcript itself is still in flight (~0.3s). Throwing it
                    // away here would silently lose a whole sentence in the modes
                    // where nothing has been typed yet, so wait for it instead. The
                    // pre-roll buffer is already capturing, so no audio is lost.
                    freezeQueuedGestureIdentity()
                    waitForPreviousUtterance()
                    return
                }
            }
            // `.error` is accepted too: a gesture armed while the previous utterance
            // was finalizing keeps its phase untouched, so if that utterance fails
            // in the 200–500ms before the long press confirms, the phase is
            // `.error` here — rejecting it would silently drop this whole sentence.
            guard phase == .arming || phase == .idle || isErrorPhase else {
                log.warning("long press ignored in phase \(String(describing: self.phase), privacy: .public) queued=\(self.startWhenSettled, privacy: .public)")
                return
            }
            beginRecording()

        case .released:
            // A dictation queued behind an unfinished one never reached `.recording`,
            // so the phase check below would drop this release on the floor and the
            // whole sentence with it. Freeze its audio out of the pre-roll buffer
            // right now: the buffer belongs to whatever gesture comes next, and a
            // later tap or shortcut must not be able to destroy a finished sentence.
            if startWhenSettled {
                // If capture failed mid-gesture (microphone died, or Secure Event
                // Input blocked it from starting) the audio is truncated or absent —
                // retain a failure marker in FIFO order instead of letting a later
                // gesture clear a global flag and silently erase this one.
                if let failureMessage = queuedGestureFailureMessage {
                    audio.stop()
                    queuedUtterances.append(.failed(message: failureMessage))
                } else {
                    let stopped = audio.stopAndDrainPreroll()
                    if stopped.captureFailed {
                        queuedUtterances.append(.failed(message: "麦克风不可用，录音已中断"))
                    } else if let identity = queuedGestureIdentity {
                        queuedUtterances.append(.captured(
                            audio: stopped.audio,
                            anchor: identity.anchor,
                            target: identity.target,
                            isRehearsal: Self.rehearsalAtQueuedRelease(identity),
                            interruptionNotice: nil
                        ))
                    } else {
                        // `.released` should only follow a confirmed long press. If the
                        // monitor violates that contract, preserve a visible outcome
                        // instead of inventing an identity at this later focus state.
                        queuedUtterances.append(.failed(message: "无法确认排队听写的原始输入位置"))
                    }
                }
                queuedGestureFailureMessage = nil
                queuedGestureIdentity = nil
                gestureOwnsCapture = false
                gestureCaptureGeneration = nil
                return
            }
            guard phase == .recording else { return }
            gestureOwnsCapture = false
            endRecording()

        case .cancelled(let cause):
            let monitoringLoss: String?
            switch cause {
            case .userGesture:
                monitoringLoss = nil
            case .monitoringLost(let message):
                monitoringLoss = message
            }
            if let monitoringLoss,
               preserveInterruptedQueuedGestureIfNeeded(message: monitoringLoss) {
                return
            }
            switch phase {
            case .arming:
                cancelCurrentGestureCapture()
                if let monitoringLoss {
                    showError(monitoringLoss)
                } else {
                    phase = .idle
                }
            case .finalizing:
                // Was a shortcut after all; drop the speculative capture and let the
                // cleanup that is still running finish normally. A confirmed queued
                // gesture was already consumed by the ownership check above.
                cancelCurrentGestureCapture()
            case .recording:
                if let monitoringLoss {
                    // The release event is gone, but the audio already captured is valid.
                    // Finalize that prefix so non-live output reaches the clipboard and
                    // show why it may be truncated once the transcript settles.
                    captureInterruptionNotice = monitoringLoss
                    endRecording()
                } else {
                    cancelCurrentGestureCapture()
                    client.cancelUtterance()
                    stopMaxDurationTimer()
                    phase = .idle
                    partialText = ""
                    accumulatedPartial = ""
                    injectedText = ""
                    lastLiveKeystrokeUptime = nil
                    liveInjectionSuppressed = false
                    liveInjectionRetryNotBeforeUptime = nil
                    liveInjectionRecoveryAttempts = 0
                    pendingLiveInjectionTarget = nil
                    previousPartialSnapshot = ""
                    utteranceRoute = nil
                    injectionTarget = nil
                    utteranceIsRehearsal = false
                }
            case .idle, .error:
                // `phase` may have changed underneath a speculative gesture when the
                // previous utterance completed or failed during the hold threshold.
                // Capture ownership, not phase, decides whether the engine must stop.
                cancelCurrentGestureCapture()
            }
        }
    }

    /// Freezes a confirmed queued gesture when the monitor disappears, regardless of
    /// whether the previous utterance is still `.finalizing`, currently showing
    /// `.error`, or has briefly reached `.idle` before its delayed drain runs.
    private func preserveInterruptedQueuedGestureIfNeeded(message: String) -> Bool {
        guard Self.shouldPreserveInterruptedQueuedGesture(
            phase: phase,
            startWhenSettled: startWhenSettled,
            gestureOwnsCapture: gestureOwnsCapture,
            hasFrozenIdentity: queuedGestureIdentity != nil
        ), let identity = queuedGestureIdentity else {
            return false
        }

        gestureOwnsCapture = false
        gestureCaptureGeneration = nil
        queuedGestureFailureMessage = nil
        queuedGestureIdentity = nil
        let stopped = audio.stopAndDrainPreroll()
        if stopped.captureFailed {
            queuedUtterances.append(.failed(message: "麦克风不可用，录音已中断"))
        } else {
            queuedUtterances.append(.captured(
                audio: stopped.audio,
                anchor: identity.anchor,
                target: identity.target,
                isRehearsal: Self.rehearsalAtQueuedRelease(identity),
                interruptionNotice: message
            ))
        }
        return true
    }

    private func cancelCurrentGestureCapture() {
        gestureOwnsCapture = false
        gestureCaptureGeneration = nil
        queuedGestureFailureMessage = nil
        queuedGestureIdentity = nil
        if startWhenSettled, queuedUtterances.isEmpty {
            // Only the in-progress gesture is abandoned. Frozen queue entries belong
            // to earlier releases and must still drain in order.
            startWhenSettled = false
            deferredStartTimer?.invalidate()
            deferredStartTimer = nil
            audio.setPrerollCapacity(seconds: 1)
        }
        audio.stop()
    }

    private func beginRecording(from start: RecordingStart = .freshGesture) {
        // `.armed` already has the engine capturing into the pre-roll buffer. Every
        // failure exit below must stop it, or the microphone stays on until quit —
        // `.released` won't stop it either, because the phase will be `.error`.
        guard !Permissions.isSecureInputEnabled else {
            audio.stop()
            gestureOwnsCapture = false
            gestureCaptureGeneration = nil
            showError("当前输入框启用了安全输入，无法听写")
            return
        }
        guard Permissions.hasMicrophone || Permissions.microphoneStatus == .notDetermined else {
            audio.stop()
            gestureOwnsCapture = false
            gestureCaptureGeneration = nil
            showError("没有麦克风权限")
            return
        }
        // Reject an incomplete direct or relay configuration before capture begins;
        // otherwise no socket can ever deliver a result and the recording would sit
        // buffered until its connection timeout.
        let route: ServiceRoute
        do {
            route = try client.routeForNextUtterance()
        } catch {
            audio.stop()
            gestureOwnsCapture = false
            gestureCaptureGeneration = nil
            showError(error.localizedDescription)
            return
        }
        let identity = Self.recordingIdentity(for: start) {
            // Only an ordinary newly-confirmed gesture reads live guide/focus state.
            self.captureCurrentGestureIdentity()
        }
        guard identity.anchor != nil || identity.isRehearsal else {
            audio.stop()
            gestureOwnsCapture = false
            gestureCaptureGeneration = nil
            showError("请先切回需要输入文字的 App")
            return
        }

        // A new utterance supersedes any completion mark still finishing its release.
        if settledAt != nil {
            settleEpoch += 1
            settledAt = nil
        }
        cancelPolish()
        phase = .recording
        partialText = ""
        accumulatedPartial = ""
        injectedText = ""
        lastLiveKeystrokeUptime = nil
        liveInjectionSuppressed = false
        liveInjectionRetryNotBeforeUptime = nil
        liveInjectionRecoveryAttempts = 0
        pendingLiveInjectionTarget = nil
        previousPartialSnapshot = ""
        pendingRawText = nil
        captureInterruptionNotice = nil
        // A fresh start clears a capture-failure marker from a gesture whose queue
        // was dissolved before the marker was consumed; the engine is retried from
        // scratch below and will re-report if the microphone is still gone.
        queuedGestureFailureMessage = nil
        utteranceGeneration += 1
        utteranceStart = Date()
        utteranceAudioBytes = 0
        utteranceHeardSignal = false
        utteranceIsRehearsal = identity.isRehearsal
        // A rehearsal types nothing, so it must not stream deltas either — that is the
        // path that puts characters on screen before the key is even released.
        utteranceTypesWhileSpeaking = !utteranceIsRehearsal && settings.typesWhileSpeaking
        utteranceRoute = route
        // Taken once, at the start. Refreshing it as each delta lands would let an
        // edit the user made mid-sentence be masked by the next delta, and the later
        // rewrite would then chew through their change.
        injectionAnchor = identity.anchor
        injectionPointerEpoch = Self.currentLiveInjectionInputEpoch()
        injectionTarget = identity.target
        injectionAbandoned = false

        beginDiagnostics(queued: false)

        client.beginUtterance()

        switch start {
        case .freshGesture:
            // No-op when `.armed` already started capture; a safety net if that path
            // was skipped. A deferred start must not call this because its buffered
            // prefix is already owned by the confirmed queued gesture.
            if let generation = audio.beginPreroll() {
                gestureCaptureGeneration = generation
            }
        case .promoteCapturedPrefix:
            break
        }
        // Both the long-press threshold and any wait behind the previous utterance are
        // part of this sentence. Promote, rather than restart, that captured prefix.
        let preroll = audio.startStreaming(
            includePreroll: true,
            nextPrerollCapacitySeconds: 1
        )
        if !preroll.isEmpty { forwardCapturedAudio(preroll) }

        startMaxDurationTimer()
        log.info("recording started")
    }

    private func endRecording() {
        trace("key_released", texts: ["typed": injectedText])
        gestureOwnsCapture = false
        let stopped = audio.stop()
        let captureFailed = stopped.captureFailed
            && stopped.generation == gestureCaptureGeneration
        gestureCaptureGeneration = nil
        stopMaxDurationTimer()
        if captureFailed {
            client.cancelUtterance()
            handleFailure("麦克风不可用，录音已中断")
            return
        }
        phase = .finalizing
        // The meter is the only thing on the pill while the tail of the transcript
        // arrives, so it has to stop reading the last level it saw before the
        // microphone went away — flat bars are what says "not listening any more".
        level = 0
        // Audio chunks cross from the capture thread to the main queue; any that were
        // already enqueued when the key went up would land *after* an immediate
        // commit, and the server drops them from the turn (commit clears its buffer).
        // Hop through the same queue so the commit runs behind every one of them —
        // otherwise a busy main thread eats the last syllable.
        let generation = utteranceGeneration
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.utteranceGeneration == generation else { return }
                // Decided here, behind the last chunk, for the same reason the commit
                // is: the tail of the capture is still on its way through this queue.
                if self.phase == .finalizing,
                   Self.captureWasDigitalSilence(
                       audioBytes: self.utteranceAudioBytes,
                       heardSignal: self.utteranceHeardSignal
                   ) {
                    // Measured: the provider never answers a turn like this, the relay
                    // gives up on it after five seconds, and that timeout is one of the
                    // wordless failures — so a dead input looked like a service that was
                    // slow three sentences in a row. Nothing was said that a transcript
                    // could hold; say what is wrong instead of sending it.
                    self.trace("capture_was_silent", fields: [
                        "audioBytes": String(self.utteranceAudioBytes)
                    ])
                    self.client.cancelUtterance()
                    self.handleFailure(Self.silentMicrophoneMessage)
                    return
                }
                self.client.commitUtterance()
            }
        }
        log.info("recording stopped after \(Date().timeIntervalSince(self.utteranceStart ?? Date()))s")
    }

    /// Every captured chunk passes through here on its way to the transcriber.
    private func forwardCapturedAudio(_ data: Data) {
        utteranceAudioBytes += data.count
        if !utteranceHeardSignal, Self.pcm16HasSignal(data) {
            utteranceHeardSignal = true
        }
        client.appendAudio(data)
    }

    static let silentMicrophoneMessage = "麦克风没有声音"

    /// Whether a PCM16 chunk holds anything a microphone could have produced.
    ///
    /// A working input is never exactly silent — a quiet room still leaves a noise
    /// floor several counts wide. A muted or dead one keeps delivering buffers on
    /// schedule with every sample at zero, which is why neither the capture-failure
    /// path nor `verifyCaptureResumed` notices it: both count buffers, not content.
    /// One count either side of zero is allowed for a converter's rounding.
    static func pcm16HasSignal(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset + 1 < raw.count {
                let sample = raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                if sample > 1 || sample < -1 { return true }
                offset += 2
            }
            return false
        }
    }

    /// A whole second of capture without a single sample above the floor is a dead
    /// microphone, not a quiet speaker. Shorter than that is left to the ordinary
    /// path: some inputs spend their first few hundred milliseconds delivering zeros
    /// while they wake, and a brief press can end inside that.
    static func captureWasDigitalSilence(audioBytes: Int, heardSignal: Bool) -> Bool {
        !heardSignal && audioBytes >= AudioCapture.bytesPerSecond
    }

    private func startMaxDurationTimer() {
        stopMaxDurationTimer()
        // `.common`, not the default mode: a safety backstop must keep ticking
        // while the menu-bar menu is open (menu tracking suspends `.default`).
        let timer = Timer(timeInterval: maxUtteranceDuration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase == .recording else { return }
                log.warning("hit max utterance duration; finalizing")
                self.endRecording()
            }
        }
        maxDurationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopMaxDurationTimer() {
        maxDurationTimer?.invalidate()
        maxDurationTimer = nil
    }

    // MARK: - Transcript

    private func handlePartialSnapshot(_ snapshot: String) {
        guard phase == .recording || phase == .finalizing else { return }
        trace("provider_partial", texts: ["snapshot": snapshot])
        accumulatedPartial = snapshot
        emitPartial()
    }

    /// How much already-typed text one interim revision may take back.
    ///
    /// Revisions of a *stable* prefix are rare and short — the model reconsidering a
    /// word, not a clause. A large one means the hypothesis was restructured, and the
    /// honest response is to stop typing and let the final's `reconcile` do it, since
    /// that path demands positive proof from the document before it deletes. This cap
    /// is what keeps a wrong backspace count from ever reaching far into the user's
    /// own text.
    private static let maxLiveRevisionCharacters = 32

    /// Types whatever part of the utterance has stopped moving but is not yet on screen.
    ///
    /// Both models reach this with a revisable snapshot of the whole sentence. Gemini,
    /// measured against the live service: `好。` → `好,` → `好, 现在` — it rewrites
    /// punctuation it already emitted, and SMART mode's whole job is to go back and
    /// delete filler words and false starts. Soniox never changes a token it has marked
    /// final, but the tail behind those is replaced wholesale by every frame.
    ///
    /// Two rules make that stream typeable. Only the prefix two consecutive hypotheses
    /// agree on is typed, so most revisions land in text that was never on screen; and
    /// when one does reach typed text, it is taken back with backspaces rather than
    /// freezing injection for the rest of the sentence — freezing is what the user saw
    /// as dictation "cutting out mid-word", with the missing half appearing only at the
    /// end.
    private func emitPartial() {
        // The service tends to open an utterance with a leading space. Whether that
        // space is wanted depends on the language at the caret — see
        // `normalizeLeadingSpace`, which `normalize` mirrors so the final transcript
        // and the typed deltas never disagree about character zero (a mismatch there
        // would make `reconcile` rewrite the entire sentence).
        let text = Self.normalizeLeadingSpace(accumulatedPartial)
        partialText = Self.normalizeCJKTypography(text)

        let previous = previousPartialSnapshot
        previousPartialSnapshot = text
        guard utteranceTypesWhileSpeaking,
              !injectionAbandoned,
              !liveInjectionSuppressed else { return }

        // Trailing spaces are dropped rather than typed: a space between two Chinese
        // characters is the interim's own artifact and would have to be deleted again
        // one hypothesis later. If the next word is Latin, the space comes back as part
        // of that word's addition.
        let stable = Self.trimmingTrailingSpaces(
            Self.normalizeCJKTypography(Self.stablePartialPrefix(previous, text))
        )
        guard stable != injectedText else { return }

        // A newline inside a synthetic Unicode run can leave the editor's caret
        // before the final characters of that run. Keep the last proven live prefix;
        // the final will replace its suffix through one clipboard paste.
        guard !TextInjector.requiresPaste(stable) else {
            liveInjectionSuppressed = true
            trace("partial_deferred", fields: ["reason": "multiline_requires_final_paste"])
            return
        }

        let shared = Self.commonPrefixLength(injectedText, stable)
        let deleteCount = injectedText.count - shared
        trace("partial_plan", texts: ["typed": injectedText, "stable": stable], fields: [
            "sharedCharacters": String(shared), "deleteCharacters": String(deleteCount)
        ])
        guard deleteCount <= Self.maxLiveRevisionCharacters else {
            log.info("interim rewrote \(deleteCount) typed characters; leaving the sentence to the final")
            return
        }
        let addition = String(Array(stable)[shared...])
        guard deleteCount > 0 || !addition.isEmpty else { return }

        // Deltas keep arriving for ~700ms after the key is released. If the user has
        // clicked elsewhere or started typing in that window, the caret is no longer
        // ours and the rest of the sentence would land in the wrong place — so stop
        // injecting rather than scattering text across their document.
        //
        // The frozen AX element is required for live typing. Some opaque editors do not
        // publish it; those controls safely fall back to final paste instead of risking
        // that partial speech is typed into a different field in the same app.
        guard let injectionAnchor, let current = currentAnchor() else {
            injectionAbandoned = true
            trace("live_injection_abandoned", fields: ["reason": "target_app_gone"])
            log.info("the frozen app disappeared; stopping injection")
            return
        }
        let anchorUnchanged = injectionAnchor == current
        guard anchorUnchanged else {
            injectionAbandoned = true
            trace("live_injection_abandoned", fields: ["reason": "app_or_foreign_input_changed"])
            log.info("the frozen field moved or foreign input arrived; stopping injection")
            return
        }
        guard Self.pointerInputStayedUnchanged(
            since: injectionPointerEpoch,
            now: Self.currentLiveInjectionInputEpoch()
        ) else {
            injectionAbandoned = true
            trace("live_injection_abandoned", fields: ["reason": "pointer_click_during_utterance"])
            log.info("a click landed during this utterance; stopping injection")
            return
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let retryIsDue = Self.shouldRetryLiveInjectionEvidence(
            hasLiveMutation: !injectedText.isEmpty,
            anchorUnchanged: true,
            nowUptime: nowUptime,
            retryNotBeforeUptime: liveInjectionRetryNotBeforeUptime,
            recoveryAttempts: liveInjectionRecoveryAttempts
        )
        let stagedConfirmationIsDue = Self.shouldConfirmStagedLiveInjectionTarget(
            hasStagedTarget: pendingLiveInjectionTarget != nil,
            hasLiveMutation: !injectedText.isEmpty,
            anchorUnchanged: true,
            nowUptime: nowUptime,
            retryNotBeforeUptime: liveInjectionRetryNotBeforeUptime
        )
        var exactElementFocused: Bool?
        var performedBlockingAXQuery = false
        var inputEpochBeforeBlockingAXQuery: LiveInjectionInputEpoch?
        var performedStagedConfirmation = false
        var recoveredCandidateToStage: TextInjectionTarget?
        var stagedCandidateToAdopt: TextInjectionTarget?
        var identityAwaitingConfirmation = false

        if let existingTarget = injectionTarget {
            // Once an utterance has captured a field, never replace that identity merely
            // because a later query is inconclusive. A fresh object could name another
            // same-app control. Retry the frozen element itself after the cooldown.
            if liveInjectionRetryNotBeforeUptime == nil || retryIsDue {
                if liveInjectionRetryNotBeforeUptime != nil {
                    liveInjectionRecoveryAttempts += 1
                }
                performedBlockingAXQuery = true
                inputEpochBeforeBlockingAXQuery = Self.currentLiveInjectionInputEpoch()
                exactElementFocused = TextInjector.focusedElementMatches(
                    existingTarget.element
                )
                if exactElementFocused == true {
                    liveInjectionRetryNotBeforeUptime = nil
                }
            }
        } else if let pendingTarget = pendingLiveInjectionTarget,
                  stagedConfirmationIsDue {
            // The candidate was discovered in an earlier main-actor turn. Revalidate
            // that exact object after the cooldown; never capture a replacement. One
            // staged candidate gets this confirmation even if discovery consumed the
            // ordinary retry cap, then a nil/false result retires it.
            performedBlockingAXQuery = true
            performedStagedConfirmation = true
            liveInjectionRecoveryAttempts += 1
            inputEpochBeforeBlockingAXQuery = Self.currentLiveInjectionInputEpoch()
            exactElementFocused = TextInjector.focusedElementMatches(pendingTarget.element)
            if Self.mayAdoptRecoveredLiveInjectionTarget(
                wasStagedBeforeCurrentProbe: true,
                anchorUnchanged: injectionAnchor == currentAnchor(),
                exactElementFocused: exactElementFocused
            ) {
                stagedCandidateToAdopt = pendingTarget
            }
        } else if retryIsDue {
            // There is no old field identity to preserve. Discover one and independently
            // prove it is focused, but only stage it in this turn. A later partial must
            // confirm the same object after the event tap has had time to observe input
            // that may have happened during these blocking cross-process calls.
            performedBlockingAXQuery = true
            liveInjectionRecoveryAttempts += 1
            inputEpochBeforeBlockingAXQuery = Self.currentLiveInjectionInputEpoch()
            if let targetPID = injectionAnchor.processIdentifier,
               let candidate = TextInjector.captureTarget(expectedPID: targetPID) {
                exactElementFocused = TextInjector.focusedElementMatches(candidate.element)
                if exactElementFocused == true {
                    recoveredCandidateToStage = candidate
                }
            }
        }

        // AX calls can block for their full messaging timeout. A click or foreign key can
        // arrive during that wait, so the pre-query anchor comparison is not authority to
        // mutate afterwards. Re-check every queried path immediately before disposition.
        if performedBlockingAXQuery, injectionAnchor != currentAnchor() {
            injectionAbandoned = true
            trace("live_injection_abandoned", fields: ["reason": "anchor_changed_during_identity_check"])
            log.info("the input anchor changed while checking field identity; stopping injection")
            return
        }
        if let inputEpochBeforeBlockingAXQuery,
           !Self.liveInjectionInputStayedUnchanged(since: inputEpochBeforeBlockingAXQuery) {
            // The event tap shares the main run loop and cannot update its timestamp
            // while AX blocks it. WindowServer counters are independent evidence that
            // a click/key arrived during that gap, so never authorize a write from the
            // stale local anchor even if the foreground PID stayed the same.
            injectionAbandoned = true
            pendingLiveInjectionTarget = nil
            trace("live_injection_abandoned", fields: ["reason": "input_counter_moved_during_identity_check"])
            log.info("hardware input arrived while checking field identity; stopping injection")
            return
        }
        if Self.fieldIdentityMismatchMayBeUnsettled(
            exactElementFocused: exactElementFocused,
            hasLiveMutation: !injectedText.isEmpty,
            keystrokeMayStillBeInFlight: Self.liveKeystrokeMayStillBeInFlight(
                postedAtUptime: lastLiveKeystrokeUptime,
                nowUptime: ProcessInfo.processInfo.systemUptime
            )
        ) {
            // Nothing is typed in this turn and nothing is given up: the next interim
            // reads the field again, and the final's own proofs still have to pass.
            trace("partial_deferred", fields: ["reason": "field_identity_unsettled_after_keystroke"])
            log.info("the field's identity has not settled after our keystroke; deferring this partial")
            return
        }
        if Self.focusMismatchMayDeferToFinalPaste(
            hasLiveMutation: !injectedText.isEmpty,
            anchorUnchanged: true,
            inputEpochUnchanged: true,
            exactElementFocused: exactElementFocused
        ) {
            // Electron/WebView can vend a new AX proxy for the same field between two
            // reads. With no mutation and no independent input evidence, that mismatch
            // is not authority to disable the ordinary PID-checked final paste — which
            // is how this sentence would otherwise reach the user's hand as a clipboard
            // they have to paste themselves. It applies to the frozen target as much as
            // to a rediscovered one: whether the gesture-start capture happened to
            // succeed must not decide whether the sentence arrives. Turn the mismatch
            // back into uncertainty and, if the cap permits, look again later.
            pendingLiveInjectionTarget = nil
            exactElementFocused = nil
            identityAwaitingConfirmation = true
            liveInjectionRetryNotBeforeUptime = Self.liveInjectionRetryDeadline(
                afterProbeAt: ProcessInfo.processInfo.systemUptime
            )
            log.info("the recovery field proxy changed without input; preserving final paste")
        }
        if let stagedCandidateToAdopt {
            injectionTarget = stagedCandidateToAdopt
            pendingLiveInjectionTarget = nil
            liveInjectionRetryNotBeforeUptime = nil
            log.info("the recovered field remained focused across retries; resuming live injection")
        } else if let recoveredCandidateToStage {
            pendingLiveInjectionTarget = recoveredCandidateToStage
            // A successful discovery is not yet authority to type. Turn it back into
            // an inconclusive result until a later partial confirms the same element.
            exactElementFocused = nil
            identityAwaitingConfirmation = true
            liveInjectionRetryNotBeforeUptime = Self.liveInjectionRetryDeadline(
                afterProbeAt: ProcessInfo.processInfo.systemUptime
            )
            log.info("the target published field identity on retry; awaiting stable confirmation")
        } else if performedBlockingAXQuery, exactElementFocused == nil {
            if performedStagedConfirmation {
                // A staged candidate receives one later confirmation opportunity. If
                // that exact object is still unpublished, retire it rather than probing
                // it forever; remaining ordinary attempts may discover a fresh stable
                // candidate, while an exhausted utterance falls back to final paste.
                pendingLiveInjectionTarget = nil
            }
            // Start the cooldown after the blocking probe finishes. Starting it before
            // AX work would let a slow query consume the whole interval and immediately
            // block the main actor again on the next queued interim.
            liveInjectionRetryNotBeforeUptime = Self.liveInjectionRetryDeadline(
                afterProbeAt: ProcessInfo.processInfo.systemUptime
            )
        }
        switch Self.liveInjectionFieldDisposition(
            anchorUnchanged: true,
            exactElementFocused: exactElementFocused,
            identityAwaitingConfirmation: identityAwaitingConfirmation
        ) {
        case .continueTyping:
            break
        case .deferToFinalPaste:
            if injectedText.isEmpty {
                // A field identity is in question, not absent. The next partial resolves
                // it; skipping this one costs latency and nothing else.
                log.info("the target's field identity is not yet confirmed; deferring this partial")
            } else {
                // Once text exists, a later recapture could bless another same-app field.
                // Stop live mutation permanently for this sentence and let final
                // reconciliation use the ownership proof for what was already typed.
                liveInjectionSuppressed = true
                log.info("exact field identity disappeared after live typing; stopping injection")
            }
            return
        case .abandonTarget:
            injectionAbandoned = true
            // The two places that log this sentence used to be told apart only by
            // elimination. This one is the field's identity, not the app or the input.
            trace("live_injection_abandoned", fields: [
                "reason": "field_identity_contradicted",
                "exactElementFocused": exactElementFocused.map { String($0) } ?? "unknown"
            ])
            log.info("the frozen field moved or foreign input arrived; stopping injection")
            return
        }

        if let injectionTarget, injectionTarget.selection != nil,
           !TextInjector.matchesInjectedTextAtOriginalSelection(
                injectedText,
                target: injectionTarget
           ) {
            if Self.liveKeystrokeMayStillBeInFlight(
                postedAtUptime: lastLiveKeystrokeUptime,
                nowUptime: ProcessInfo.processInfo.systemUptime
            ) {
                // Two interims back to back: the document has not taken in the keystroke
                // the first one posted. Abandoning here would send the whole rest of the
                // sentence to the clipboard for a caret that is merely late. Nothing is
                // typed in this turn; the next interim, or the final, asks again.
                trace("partial_deferred", fields: ["reason": "previous_keystroke_in_flight"])
                log.info("the previous live keystroke has not landed yet; deferring this partial")
                return
            }
            injectionAbandoned = true
            trace("live_injection_abandoned", fields: ["reason": "ownership_proof_rejected"])
            log.info("the live insertion caret no longer owns its original range; stopping injection")
            return
        }

        if deleteCount > 0 {
            guard Permissions.hasAccessibility,
                  !Permissions.isSecureInputEnabled,
                  injectionAnchor.processIdentifier != nil else {
                injectionAbandoned = true
                trace("live_injection_abandoned", fields: ["reason": "revision_has_no_inspection_path"])
                log.warning("interim revision has no safe text-inspection path; stopping live injection")
                return
            }
            // Verify ownership at the original selection, not merely an equal suffix.
            // A user can type the same character after ours; suffix equality would then
            // authorize Backspace against their character. Exact field, predicted caret,
            // and original insertion range all have to agree twice.
            //
            // A field with no range has none of this to offer, and its identity — or,
            // where not even that was captured, the anchor and the pointer counters —
            // stands in for it. See `interimRevisionMayDelete`. The proofs are computed
            // only where they can answer: `matchesInjectedTextAtOriginalSelection`
            // returns `false` for a missing range after paying for an AX call first.
            let provableTarget = injectionTarget.flatMap {
                $0.selection == nil ? nil : $0
            }
            let firstOwnershipProof = provableTarget.map {
                TextInjector.matchesInjectedTextAtOriginalSelection(injectedText, target: $0)
            } ?? false
            let recheckedOwnershipProof = firstOwnershipProof
                ? provableTarget.map {
                    TextInjector.matchesInjectedTextAtOriginalSelection(injectedText, target: $0)
                } ?? false
                : false
            // The baseline for the input re-check is the reading taken before this
            // turn's blocking AX work, when there was any. A turn that made no such call
            // has no window to re-verify, and reading the counters now makes that
            // explicit rather than failing closed on a gap that does not exist.
            let epochBeforeAXWork = inputEpochBeforeBlockingAXQuery
                ?? Self.currentLiveInjectionInputEpoch()
            guard Self.interimRevisionMayDelete(
                fieldPublishesTextRange: provableTarget != nil,
                firstOwnershipProof: firstOwnershipProof,
                recheckedOwnershipProof: recheckedOwnershipProof,
                sameElementStillFocused: injectionTarget.flatMap {
                    TextInjector.focusedElementMatches($0.element)
                }
            ), Permissions.hasAccessibility,
               !Permissions.isSecureInputEnabled else {
                injectionAbandoned = true
                trace("live_injection_abandoned", fields: ["reason": "interim_text_unproven_before_delete"])
                log.warning("the document cannot prove the interim text before the caret; stopping live injection")
                return
            }
            // Last, because the guard above can block inside its own autoclosure.
            guard destructiveWriteIsStillAuthorized(epochBeforeAXWork: epochBeforeAXWork) else {
                injectionAbandoned = true
                trace("live_injection_abandoned", fields: ["reason": "input_arrived_while_authorizing_delete"])
                log.warning("input arrived while the interim delete was being authorized; stopping live injection")
                return
            }
            TextInjector.deleteBackward(count: deleteCount)
        }
        if deleteCount == 0,
           let inputEpochBeforeBlockingAXQuery,
           !Self.liveInjectionInputStayedUnchanged(since: inputEpochBeforeBlockingAXQuery) {
            // Selection/text ownership checks above can block just like the focus read.
            // Revalidate the independent input counters after the last such query and
            // immediately before the append-only mutation.
            injectionAbandoned = true
            trace("live_injection_abandoned", fields: ["reason": "input_counter_moved_during_range_proof"])
            log.info("hardware input arrived while proving the insertion range; stopping injection")
            return
        }
        if !addition.isEmpty { TextInjector.type(addition) }
        injectedText = stable
        lastLiveKeystrokeUptime = ProcessInfo.processInfo.systemUptime
        trace("partial_posting_finished", texts: ["believedTyped": injectedText])
    }

    /// The part of the hypothesis that has stopped moving: what two consecutive
    /// interim snapshots agree on. Weak evidence, but it is the evidence a revisable
    /// stream offers, and it keeps the still-volatile tail off the screen.
    static func stablePartialPrefix(_ previous: String, _ current: String) -> String {
        String(current.prefix(commonPrefixLength(previous, current)))
    }

    static func trimmingTrailingSpaces(_ text: String) -> String {
        var result = text
        while result.last == " " { result.removeLast() }
        return result
    }

    /// Makes an interim hypothesis look like the sentence the final will produce.
    ///
    /// Measured: `gemini-3.5-transcribe-live` writes its interim with a space between
    /// every word and with ASCII punctuation — `好 , 现在 测试 一下 效果 .` — and the
    /// final rewrites both. Typing that verbatim is what the user reported as spaces
    /// everywhere and punctuation that "makes no sense". The spacing half could not
    /// even be repaired at the end: `reconcile` deliberately leaves whitespace-only
    /// differences alone rather than rewriting a whole line for them, so those spaces
    /// would have survived into the finished sentence.
    ///
    /// Both rules require a CJK neighbour, so Latin text keeps its ordinary spacing
    /// and its ASCII punctuation — `用 GPT 测试` keeps both of its spaces.
    ///
    /// With `widensPunctuation: false` only the space rule runs, and only before a CJK
    /// character. That is the form an authoritative final gets: a stray space between
    /// two CJK characters is an artifact, but its punctuation is the provider's
    /// decision — widening there turned `报告.pdf` into `报告。pdf` and `等等...` into
    /// `等等。。。` in the delivered text, where before the raw final had put the ASCII
    /// form back.
    static func normalizeCJKTypography(_ text: String, widensPunctuation: Bool = true) -> String {
        let characters = Array(text)
        var result = ""
        result.reserveCapacity(characters.count)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == " ",
               let previous = result.last, Self.isCJK(previous),
               let next = characters[(index + 1)...].first(where: { $0 != " " }),
               Self.isCJK(next) || (widensPunctuation && Self.fullwidthPunctuation[next] != nil) {
                index += 1
                continue
            }
            if widensPunctuation,
               let fullwidth = Self.fullwidthPunctuation[character],
               let previous = result.last, Self.isCJK(previous) {
                result.append(fullwidth)
                index += 1
                continue
            }
            result.append(character)
            index += 1
        }
        return result
    }

    private static let fullwidthPunctuation: [Character: Character] = [
        ",": "，", ".": "。", "?": "？", "!": "！", ":": "：", ";": "；",
    ]

    static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x303F,   // CJK punctuation
             0x3040...0x30FF,   // kana
             0x3400...0x4DBF,   // ideographs, extension A
             0x4E00...0x9FFF,   // ideographs
             0xFF00...0xFFEF:   // fullwidth forms
            return true
        default:
            return false
        }
    }

    private func handleCompleted(_ transcript: String) {
        trace("provider_final", texts: ["raw": transcript])
        let final = normalize(transcript)

        // The completed transcript is authoritative — when it comes back empty,
        // provisional deltas already typed are overridden and must come back out,
        // the same rule the stripped-trailing-period path applies in `finish`.
        // Leaving them would strand text in the document that neither the final
        // result nor history accounts for. Deleting the *whole* sentence is the
        // maximal destructive case though, so unlike a partial rewrite it demands
        // positive AX proof that exactly our ghost text sits before the caret in
        // the app we typed it into — targets that cannot prove it (no AX ranges)
        // keep the ghost text, which the user can delete by hand; text destroyed
        // by unverified backspaces cannot be brought back.
        if final.isEmpty, utteranceTypesWhileSpeaking, !injectedText.isEmpty,
           Permissions.hasAccessibility, !Permissions.isSecureInputEnabled {
            if TextInjector.matchesTextImmediatelyBeforeCaret(
                injectedText,
                expectedProcessIdentifier: injectionAnchor?.processIdentifier
            ) == true {
                reconcile(with: "")
            } else {
                log.warning("empty final transcript, but the ghost deltas cannot be verified; leaving them")
            }
        }

        let routeIsUnpolished = utteranceRoute.map { !$0.provider.requiresSeparatePolish } ?? false
        let delivered = Self.deliverableFinal(final, provider: utteranceRoute?.provider)

        // Someone is already speaking the next sentence: emit this one as-is rather
        // than spending another 1.5s on cleanup while they wait.
        if startWhenSettled {
            finish(with: delivered.isEmpty ? nil : delivered)
            startDeferredIfPending()
            return
        }

        guard !final.isEmpty else {
            log.info("empty transcript; nothing to insert")
            finish(with: nil)
            return
        }

        if routeIsUnpolished {
            finish(with: delivered, confirmsCleanup: true)
            return
        }

        // Stay in `.finalizing` while cleaning up, so the HUD keeps showing that
        // something is still happening.
        pendingRawText = final
        let generation = utteranceGeneration
        guard let route = utteranceRoute else {
            pendingRawText = nil
            finish(with: final)
            reportPolishFailure("当前听写没有可用的网络路由")
            return
        }
        cancelPolish()
        isPolishing = true
        polishTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.polisher.polish(final, route: route)
            guard !Task.isCancelled,
                  self.utteranceGeneration == generation,
                  self.pendingRawText == final else {
                log.info("cleanup finished after the utterance was already settled; discarding")
                return
            }
            self.polishTask = nil
            self.pendingRawText = nil

            var result = final
            var notice: String?
            var cleanupSucceeded = false
            switch outcome {
            case .cleaned(let text):
                result = text
                cleanupSucceeded = true
                // Working again — so if it breaks a second time, say so a second time.
                self.reportedPolishNotice = nil
            case .unchanged(let reason):
                notice = reason
            }

            // The polisher trims outer whitespace, which would undo the deliberate
            // leading space kept by `normalizeLeadingSpace` and glue the sentence
            // to the word before the caret.
            if final.hasPrefix(" "), !result.hasPrefix(" ") { result = " " + result }
            let captureWasInterrupted = self.captureInterruptionNotice != nil
            self.finish(with: result, confirmsCleanup: cleanupSucceeded)
            // After `finish`, never before: its `defer` resets the phase, which would
            // wipe the notice off the pill in the same frame it went up.
            if let notice, !captureWasInterrupted { self.reportPolishFailure(notice) }
        }
    }

    /// The provider's final in the form it is delivered and reconciled against.
    ///
    /// A provider that delivers the sentence as spoken has no cleanup pass, inside the
    /// turn or after it, so nothing else will bring its final into line with what live
    /// typing put on screen — and live typing wrote it under `normalizeCJKTypography`.
    /// Measured on Soniox (2026-11-22): its final kept a space after one `。` (not after
    /// the next), the typed text had none, and a sentence that should have ended in a
    /// four-character append became −24 +29 from that full stop, with the space bound
    /// for the document as well. Spaces only — the final's punctuation is left as the
    /// provider wrote it.
    ///
    /// Every other final is delivered untouched: Gemini SMART's is already clean, and a
    /// route with its own cleanup pass hands that pass the raw text.
    static func deliverableFinal(_ final: String, provider: TranscriptionProvider?) -> String {
        provider?.finalIsUncleaned == true
            ? normalizeCJKTypography(final, widensPunctuation: false)
            : final
    }

    /// Holds the new dictation until the previous transcript lands, then starts it.
    ///
    /// Deliberately does not cancel the previous utterance to protect the pre-roll:
    /// in paste and clipboard modes nothing has been emitted yet, so cancelling would
    /// silently lose that whole sentence. Growing the buffer costs a little memory;
    /// cancelling costs the user their words.
    private func waitForPreviousUtterance() {
        audio.setPrerollCapacity(seconds: queuedPrerollCapacitySeconds)
        guard !startWhenSettled else { return }
        startWhenSettled = true
        log.info("previous transcript still in flight; holding the new utterance")

        armDeferredStartBackstop()
    }

    /// Keeps the controller-level backstop behind the client's current legal deadline.
    /// The client can extend that deadline when a slow connection becomes ready or when
    /// the server acknowledges a long upload, so every firing re-checks and reschedules.
    private func armDeferredStartBackstop() {
        deferredStartTimer?.invalidate()
        let delay = Self.deferredBackstopDelay(
            clientDeadline: client.currentUtteranceTimeoutDeadline,
            now: Date()
        )
        // `.common`, not the default mode: this backstop must keep ticking while
        // the menu-bar menu is open (menu tracking suspends `.default`).
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.startWhenSettled else { return }
                if let deadline = self.client.currentUtteranceTimeoutDeadline,
                   deadline > Date() {
                    self.armDeferredStartBackstop()
                    return
                }
                log.warning("previous utterance exceeded its authoritative timeout")
                self.client.cancelUtterance()
                self.pendingRawText = nil
                // Visible, unlike the old direct phase reset: if the client's own
                // timeout callback vanished, the sentence must not disappear silently.
                self.handleFailure("等待上一句转写结果超时")
            }
        }
        deferredStartTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    static func deferredBackstopDelay(
        clientDeadline: Date?,
        now: Date,
        minimumDelay: TimeInterval = 30
    ) -> TimeInterval {
        guard let clientDeadline else { return minimumDelay }
        // One second ensures the client's authoritative timer and failure callback get
        // the first chance to settle the utterance when both live on the main run loop.
        return max(minimumDelay, clientDeadline.timeIntervalSince(now) + 1)
    }

    /// Starts the dictation that was held back, provided the key is still down.
    private func startDeferredIfPending() {
        guard startWhenSettled else { return }
        startWhenSettled = false
        deferredStartTimer?.invalidate()
        deferredStartTimer = nil

        if !queuedUtterances.isEmpty {
            // Committing a queued utterance has exactly one way to fail — resolving the
            // route — and that failure is never per-sentence: a credential deleted, or a
            // connection mode switched to one that has none, breaks every entry behind
            // this one too. So probe before dequeuing. Dequeuing first and discovering
            // it afterwards destroyed already-spoken audio one entry at a time and put
            // the same error pill on screen once per sentence, 1.2 s apart. The audio
            // still cannot go anywhere — it is raw PCM with no transcript, so there is
            // nothing to fall back to the clipboard with — but say it once, and say how
            // many sentences went with it.
            if case .captured = queuedUtterances[0], let reason = queuedRouteFailure() {
                let lost = queuedUtterances.count
                queuedUtterances.removeAll()
                let hasAnotherGesture = hotKey.isGestureActive
                    || queuedGestureFailureMessage != nil
                if hasAnotherGesture {
                    startWhenSettled = true
                    audio.setPrerollCapacity(seconds: queuedPrerollCapacitySeconds)
                } else {
                    audio.setPrerollCapacity(seconds: 1)
                }
                handleFailure(lost > 1 ? "\(reason)（排队的 \(lost) 句听写已丢弃）" : reason)
                return
            }

            // Already spoken and released — settle the oldest outcome in FIFO order.
            // A capture failure is an outcome too; keeping it in the queue prevents a
            // later healthy gesture from erasing or inheriting that failure.
            let next = queuedUtterances.removeFirst()
            switch next {
            case .captured:
                let hasAnotherGesture = !queuedUtterances.isEmpty
                    || hotKey.isGestureActive
                    || queuedGestureFailureMessage != nil
                if let message = commitQueuedUtterance(next) {
                    if hasAnotherGesture {
                        startWhenSettled = true
                        audio.setPrerollCapacity(seconds: queuedPrerollCapacitySeconds)
                    } else {
                        audio.setPrerollCapacity(seconds: 1)
                    }
                    handleFailure(message)
                } else if hasAnotherGesture {
                    waitForPreviousUtterance()
                } else {
                    audio.setPrerollCapacity(seconds: 1)
                    audio.stop()
                    gestureCaptureGeneration = nil
                }
            case .failed(let message):
                let hasAnotherGesture = !queuedUtterances.isEmpty
                    || hotKey.isGestureActive
                    || queuedGestureFailureMessage != nil
                if hasAnotherGesture {
                    startWhenSettled = true
                    audio.setPrerollCapacity(seconds: queuedPrerollCapacitySeconds)
                } else {
                    audio.setPrerollCapacity(seconds: 1)
                }
                handleFailure(message)
            }
            return
        }

        if let failureMessage = queuedGestureFailureMessage {
            // Capture for this gesture failed while it was being spoken; its audio
            // is gone. Now that the previous utterance has settled, say so.
            queuedGestureFailureMessage = nil
            audio.setPrerollCapacity(seconds: 1)
            handleFailure(failureMessage)
            return
        }
        switch Self.deferredGestureDisposition(
            isGestureActive: hotKey.isGestureActive,
            frozenIdentity: queuedGestureIdentity
        ) {
        case .inactive:
            // No live gesture — either never spoken (key went up before the long
            // press confirmed) or abandoned by a chord, in which case the physical
            // key may still be down but its release will never be reported.
            audio.setPrerollCapacity(seconds: 1)
            audio.stop()
            gestureCaptureGeneration = nil
            return
        case .awaitingLongPress:
            // The preceding utterance settled during this gesture's hold threshold.
            // Keep its existing pre-roll, but do not turn a tap/shortcut into dictation.
            // If the threshold is crossed, `.longPressBegan` follows the ordinary
            // `.arming` path and captures identity at that confirmation moment.
            audio.setPrerollCapacity(seconds: 1)
            phase = .arming
            lastError = nil
            return
        case .startRecording(let start):
            // Consume the frozen identity exactly once. Key-up now follows the normal
            // `.recording` path and cannot enqueue the same gesture a second time.
            queuedGestureIdentity = nil
            beginRecording(from: start)
            // Successful promotion already reset this atomically after detaching the
            // full prefix. This also restores the ordinary cap on an early failure,
            // where `beginRecording` stopped capture before reaching that transition.
            audio.setPrerollCapacity(seconds: 1)
        }
    }

    /// A queued gesture can wait behind several already-frozen turns, each with its
    /// own response timeout. Size the current pre-roll for the full 120 s gesture plus
    /// that queueing delay instead of silently retaining only the last 30 seconds.
    private var queuedPrerollCapacitySeconds: Int {
        min(600, 150 + queuedUtterances.count * 40)
    }

    /// Why no queued utterance can be committed right now, or nil if one can.
    ///
    /// Cheap: with a socket already up this returns the live route without touching the
    /// Keychain, and it is only consulted on the queued path.
    private func queuedRouteFailure() -> String? {
        do {
            _ = try client.routeForNextUtterance()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Sends a fully captured utterance straight to the transcriber.
    ///
    /// Unlike `beginRecording` this never touches the microphone pipeline: the audio
    /// was frozen when the key was released, and both the engine and the pre-roll
    /// buffer may already belong to the next dictation. The anchor was frozen when
    /// the long press was confirmed, so the text goes where the user began speaking —
    /// if they have switched apps since, the anchor mismatch downstream keeps it out
    /// of the wrong window. The output mode is deliberately *not* frozen: it must
    /// match the session that will transcribe this audio, which is whatever is
    /// current now (a settings change mid-queue reconnects at the settle boundary,
    /// right before this call) — a mode frozen at release time would expect deltas
    /// from a model that no longer streams them, or vice versa.
    private func commitQueuedUtterance(_ utterance: QueuedUtterance) -> String? {
        guard case .captured(
            let audio,
            let anchor,
            let target,
            let isRehearsal,
            let interruptionNotice
        ) = utterance else {
            return "排队的听写内容无效"
        }
        let route: ServiceRoute
        do {
            route = try client.routeForNextUtterance()
        } catch {
            return error.localizedDescription
        }
        cancelPolish()
        partialText = ""
        accumulatedPartial = ""
        injectedText = ""
        lastLiveKeystrokeUptime = nil
        liveInjectionSuppressed = false
        liveInjectionRetryNotBeforeUptime = nil
        liveInjectionRecoveryAttempts = 0
        pendingLiveInjectionTarget = nil
        previousPartialSnapshot = ""
        pendingRawText = nil
        utteranceGeneration += 1
        utteranceStart = Date()
        utteranceRoute = route
        injectionAnchor = anchor
        injectionPointerEpoch = Self.currentLiveInjectionInputEpoch()
        // The target and rehearsal identity describe where this sentence was spoken.
        // Re-capturing either now would let a later focus move or guide close retarget it.
        injectionTarget = target
        utteranceIsRehearsal = isRehearsal
        utteranceTypesWhileSpeaking = !utteranceIsRehearsal && settings.typesWhileSpeaking
        injectionAbandoned = false
        captureInterruptionNotice = interruptionNotice
        phase = .finalizing

        beginDiagnostics(queued: true)
        client.beginUtterance()
        if !audio.isEmpty { client.appendAudio(audio) }
        client.commitUtterance()
        log.info("committed a queued utterance of \(audio.count) bytes")
        return nil
    }

    /// Settles the utterance now, without waiting for cleanup to come back.
    private func settleImmediately() {
        guard phase == .finalizing else { return }
        cancelPolish()
        // Invalidate the in-flight cleanup so its result cannot arrive later and
        // rewrite text that by then belongs to a different sentence.
        utteranceGeneration += 1
        let raw = pendingRawText
        pendingRawText = nil
        if raw == nil {
            // The transcript itself had not arrived yet. Tell the client to stop
            // expecting it; in live-typing mode the deltas are already on screen.
            client.cancelUtterance()
        }
        finish(with: raw)
    }

    private func cancelPolish() {
        polishTask?.cancel()
        polishTask = nil
        isPolishing = false
    }

    /// Emits the finished text and returns to idle.
    private func finish(with text: String?, confirmsCleanup: Bool = false) {
        trace("finish_input", texts: ["text": text ?? "", "typed": injectedText], fields: [
            "confirmsCleanup": String(confirmsCleanup)
        ])
        let interruptionNotice = captureInterruptionNotice
        // A sentence that could not be put at the caret is handed to the clipboard, and
        // until now nothing said so: the pill finished as if the text had landed.
        let clipboardFallbacksBefore = TextInjector.clipboardFallbackCount
        let hadLiveText = !injectedText.isEmpty
        defer {
            DictationDiagnostics.end(reason: "finish")
            partialText = ""
            accumulatedPartial = ""
            injectedText = ""
            lastLiveKeystrokeUptime = nil
            liveInjectionSuppressed = false
            liveInjectionRetryNotBeforeUptime = nil
            liveInjectionRecoveryAttempts = 0
            pendingLiveInjectionTarget = nil
            previousPartialSnapshot = ""
            utteranceRoute = nil
            injectionTarget = nil
            utteranceIsRehearsal = false
            captureInterruptionNotice = nil
            isPolishing = false
            phase = .idle
            if let interruptionNotice {
                showError(interruptionNotice)
            } else if TextInjector.clipboardFallbackCount != clipboardFallbacksBefore {
                showError(Self.clipboardFallbackNotice(hadLiveText: hadLiveText))
            }
        }

        guard var text, !text.isEmpty else { return }

        // Strip at the very end only, and only one: "3.14" and "U.S." mid-sentence
        // stay intact. Question and exclamation marks are deliberate and kept. In
        // live-typing mode the period is already on screen; `reconcile` below sees
        // the one-character difference and deletes just it.
        if settings.stripTrailingPeriod, text.last == "。" || text.last == "." {
            text.removeLast()
            if text.isEmpty {
                // The whole utterance was a single period. In live-typing mode it is
                // already on screen — reconciling against nothing takes it back out.
                if utteranceTypesWhileSpeaking { reconcile(with: "") }
                return
            }
        }

        trace("delivery_final", texts: ["text": text, "typed": injectedText])
        let canPostSyntheticEvents = Permissions.hasAccessibility
            && !Permissions.isSecureInputEnabled
        if utteranceIsRehearsal {
            // 试一下 in the first-run guide. Nothing is typed and nothing is put on the
            // clipboard either: there is no sentence at risk here, only a sample the
            // guide is about to show, and quietly replacing the user's clipboard with
            // it would be a side effect nobody asked for.
            log.info("rehearsal finished; showing the transcript in the guide only")
        } else if !canPostSyntheticEvents {
            // TCC can be revoked, or the same app can enter a password field, while
            // the transcript/cleanup is still in flight. Synthetic paste/backspace
            // is then discarded by macOS. Keep the sentence recoverable instead of
            // reporting it in history while putting it nowhere.
            log.warning("text injection became unavailable while finalizing; copying transcript")
            TextInjector.copyToClipboard(text)
        } else if utteranceTypesWhileSpeaking {
            reconcile(with: text)
        } else if let targetPID = injectionAnchor?.processIdentifier,
                  targetPID != ProcessInfo.processInfo.processIdentifier,
                  targetPID == NSWorkspace.shared.frontmostApplication?.processIdentifier {
            // `paste` revalidates the app, and the frozen element and caret wherever the
            // control publishes them, immediately before mutating the pasteboard or
            // posting ⌘V. Failure keeps the full transcript on the clipboard.
            TextInjector.paste(text, targetPID: targetPID)
        } else {
            // The transcript takes a second or two to arrive after the key goes up.
            // If the user has ⌘Tab'd away in that window, pasting would drop the
            // sentence into the wrong app — put it on the clipboard instead.
            log.info("frontmost app changed since dictation; copying instead of pasting")
            TextInjector.copyToClipboard(text)
        }

        history.insert(TranscriptEntry(text: text, date: Date()), at: 0)
        if history.count > 50 { history.removeLast(history.count - 50) }
        if confirmsCleanup { markSettled() }
    }

    /// What the pill says when a sentence went to the clipboard instead of the caret.
    /// With part of it already typed, a paste would repeat that part — so the words
    /// say what the clipboard holds rather than what to press.
    static func clipboardFallbackNotice(hadLiveText: Bool) -> String {
        hadLiveText ? "完整内容已复制" : "已复制，按 ⌘V 粘贴"
    }

    /// Says that cleanup is done, for a beat after it is.
    ///
    /// Only on the cleanup path, and only where text was actually emitted. Without
    /// cleanup the whole thing is over in the time it takes to lift a finger, and
    /// nobody waiting that long needs to be told it finished.
    private func markSettled() {
        settleEpoch += 1
        let epoch = settleEpoch
        settledAt = Date()
        // 0.2 s gather + 0.25 s hold + 0.35 s release.
        log.info("cleanup settled; holding the mark")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.settleEpoch == epoch else { return }
                self.settledAt = nil
            }
        }
    }

    /// Fixes up already-typed text if the final text differs from what the deltas typed.
    ///
    /// Keystrokes can only delete backwards from the caret, so any difference forces
    /// retyping everything from that point on. A change in the first few characters
    /// therefore rewrites the whole sentence, which the user sees as a flash.
    private func reconcile(with final: String) {
        let typed = injectedText
        guard typed != final else { return }

        // The realtime model emits a space after Chinese punctuation and the cleanup
        // pass takes it back out. That lands a difference near the start of the
        // sentence and would rewrite the entire line for a change nobody asked for —
        // so whitespace-only differences are left alone. Checked before the anchor:
        // nothing meaningful is missing, so it should not touch the clipboard either.
        guard typed.ignoringWhitespace != final.ignoringWhitespace else {
            trace("rewrite_skipped", fields: ["reason": "whitespace_only"])
            log.info("whitespace-only difference; leaving typed text as is")
            return
        }

        // Cleanup runs asynchronously, and in that window the user may have clicked
        // elsewhere, kept typing, or switched app. Backspacing then would chew through
        // text that is not ours. When in doubt, leave the un-cleaned text alone — but
        // what is on screen is incomplete or unpolished (`typed != final` here), so
        // put the full transcript on the clipboard rather than losing the tail.
        guard !injectionAbandoned,
              let injectionAnchor,
              let current = currentAnchor(),
              let targetPID = injectionAnchor.processIdentifier,
              injectionAnchor == current,
              injectionTarget.map(TextInjector.targetIsStillFocused) ?? true else {
            // Everything this guard defends is text of ours that is already on screen.
            // When live typing never produced any — a click into the field after the
            // key went down is enough to stop it — there is nothing to defend, and the
            // sentence is in exactly the position a paste-mode sentence is in: deliver
            // it the way that mode does. Measured: without this the whole sentence went
            // to the clipboard and nothing at all appeared.
            if Self.untypedFinalMayPasteAtCaret(
                typedIsEmpty: typed.isEmpty,
                targetPID: self.injectionAnchor?.processIdentifier,
                ownPID: ProcessInfo.processInfo.processIdentifier,
                frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
            ), let targetPID = self.injectionAnchor?.processIdentifier {
                trace("rewrite_fallback", fields: ["reason": "nothing_typed_paste_at_caret"])
                log.info("live typing never started; pasting the transcript at the caret")
                TextInjector.paste(final, targetPID: targetPID)
                return
            }
            trace("rewrite_fallback", fields: ["reason": "anchor_or_focus_changed"])
            log.info("focus moved since the text was typed; full transcript copied to clipboard")
            TextInjector.copyToClipboard(final)
            return
        }

        // A live model is allowed to produce no deltas. In that case use the proven
        // paste path rather than unacknowledged Unicode typing for the entire result.
        if typed.isEmpty {
            TextInjector.paste(final, targetPID: targetPID)
            return
        }

        // Every branch below asks the document to confirm what live typing put there.
        // Let the last of it arrive first.
        awaitLastLiveKeystroke(typed: typed)

        let shared = Self.commonPrefixLength(typed, final)
        let deleteCount = typed.count - shared
        let addition = String(Array(final)[shared...])
        // `notice`, not `info`: this is the one line that settles whether the blind
        // delete an opaque field permits is actually needed, and `info` lives in a
        // memory ring buffer that `log show` loses within hours. `opaque` marks the
        // field that had no capturable identity — the case where `deleteCount > 0`
        // means backspacing on the anchor alone. If that stays rare, the cheaper
        // append-only rule would have done; if it is the norm, refusing the delete
        // would send most sentences to the clipboard.
        let opaqueField = injectionTarget == nil
        trace("final_rewrite_plan", texts: ["typed": typed, "final": final, "addition": addition], fields: [
            "sharedCharacters": String(shared), "deleteCharacters": String(deleteCount)
        ])
        log.notice("rewriting from char \(shared): -\(deleteCount) +\(addition.count) opaque=\(opaqueField)")

        if TextInjector.requiresPaste(addition) {
            trace("multiline_rewrite_uses_paste")
            TextInjector.paste(addition, targetPID: targetPID, replacing: .init(
                deletedText: String(typed.dropFirst(shared)),
                fallbackText: final,
                authorize: { [self] in
                    multilineReplacementIsAuthorized(typed: typed, targetPID: targetPID)
                }
            ))
            return
        }

        if deleteCount > 0 {
            guard Self.pointerInputStayedUnchanged(
                since: injectionPointerEpoch,
                now: Self.currentLiveInjectionInputEpoch()
            ) else {
                trace("rewrite_fallback", fields: ["reason": "pointer_changed"])
                log.warning("a click landed during this utterance; copying corrected transcript")
                TextInjector.copyToClipboard(final)
                return
            }
            // The PID-level anchor above cannot see a focus move *within* the app
            // (programmatic, or a click — no foreign keystroke involved), so deletion
            // needs positive evidence about the exact text at its original insertion
            // point; element identity alone cannot authorize destructive key events.
            let epochBeforeAXWork = Self.currentLiveInjectionInputEpoch()
            let hasOriginalSelectionProof = injectionTarget?.selection != nil
            let typedTextProof: Bool? = hasOriginalSelectionProof
                ? injectionTarget.map {
                    TextInjector.matchesInjectedTextAtOriginalSelection(typed, target: $0)
                }
                : TextInjector.matchesTextImmediatelyBeforeCaret(
                    typed,
                    expectedProcessIdentifier: targetPID
                )
            trace("final_text_proof", fields: [
                "matches": typedTextProof.map { String($0) } ?? "unknown",
                "hasOriginalSelectionProof": String(hasOriginalSelectionProof)
            ])
            guard Self.rewriteMayDelete(
                typedTextStillBeforeCaret: typedTextProof,
                sameElementStillFocused: injectionTarget.flatMap {
                    TextInjector.focusedElementMatches($0.element)
                }
            ) else {
                // Either the target app transformed our keystrokes (smart quotes,
                // autocorrect, input-method composition) so backspacing by our original
                // count would cross into the user's text, or the control offers no text
                // proof that can safely authorize deletion.
                trace("rewrite_fallback", fields: ["reason": "text_proof_rejected"])
                log.warning("the document no longer agrees that our text is before the caret; copying corrected transcript")
                TextInjector.copyToClipboard(final)
                return
            }
            // The AX text query above can block for its full messaging timeout, so the
            // text verdict is re-taken immediately before the destructive key events.
            // A timeout or missing range on either read fails closed.
            let recheckedTextProof = typedTextProof == nil
                ? nil
                : hasOriginalSelectionProof
                    ? injectionTarget.map {
                        TextInjector.matchesInjectedTextAtOriginalSelection(typed, target: $0)
                    }
                    : TextInjector.matchesTextImmediatelyBeforeCaret(
                        typed,
                        expectedProcessIdentifier: targetPID
                    )
            trace("final_text_recheck", fields: [
                "matches": recheckedTextProof.map { String($0) } ?? "unknown"
            ])
            guard Self.rewriteMayStillDelete(
                firstTextProof: typedTextProof,
                recheckedTextProof: recheckedTextProof,
                sameElementStillFocused: injectionTarget.flatMap {
                    TextInjector.focusedElementMatches($0.element)
                }
            ) else {
                trace("rewrite_fallback", fields: ["reason": "text_recheck_rejected"])
                log.warning("focus moved while the document was being read; copying corrected transcript")
                TextInjector.copyToClipboard(final)
                return
            }
            guard destructiveWriteIsStillAuthorized(epochBeforeAXWork: epochBeforeAXWork) else {
                trace("rewrite_fallback", fields: ["reason": "input_changed_during_proof"])
                log.warning("input arrived while the final delete was being authorized; copying corrected transcript")
                TextInjector.copyToClipboard(final)
                return
            }
            TextInjector.deleteBackward(count: deleteCount)
        }
        if deleteCount == 0, !addition.isEmpty {
            let ownershipProof: Bool? = injectionTarget.map { target in
                if target.selection != nil {
                    return TextInjector.matchesInjectedTextAtOriginalSelection(
                        typed,
                        target: target
                    )
                }
                // `!= false`, not `== true`: this control published no range, so the
                // element read is all there is, and collapsing its silence into a denial
                // would refuse a suffix for a slow AX reply. An explicit mismatch still
                // refuses. See `finalAdditionMayType`.
                return TextInjector.focusedElementMatches(target.element) != false
            }
            guard Self.finalAdditionMayType(
                originalFieldOwnershipProof: ownershipProof
            ) else {
                trace("rewrite_fallback", fields: ["reason": "suffix_ownership_rejected"])
                log.warning("the original field cannot be proven before final suffix typing; copying corrected transcript")
                TextInjector.copyToClipboard(final)
                return
            }
        }
        if !addition.isEmpty {
            TextInjector.type(addition)
        }
        trace("final_posting_finished", fields: ["editorAcknowledgement": "unavailable"])
    }


    /// Holds the final back until the target has taken in the last live keystroke, for
    /// at most what is left of `liveKeystrokeSettleWindow`.
    ///
    /// Only where waiting can change the answer: a field that publishes a text range, a
    /// keystroke young enough to be in flight, and a document that does not yet agree.
    /// Every other sentence passes straight through, and a sentence that does wait was
    /// headed for the clipboard without it.
    ///
    /// This blocks the main actor rather than yielding it. Yielding would let the next
    /// partial, a key press or a reconnect run against an utterance that is half
    /// finished; the AX reads this sits between already block for longer.
    ///
    /// It proves nothing by itself. When it returns, the caller's own proofs run exactly
    /// as before and still refuse a field that does not agree.
    private func awaitLastLiveKeystroke(typed: String) {
        guard let target = injectionTarget, target.selection != nil,
              Self.liveKeystrokeMayStillBeInFlight(
                postedAtUptime: lastLiveKeystrokeUptime,
                nowUptime: ProcessInfo.processInfo.systemUptime
              ),
              !TextInjector.matchesInjectedTextAtOriginalSelection(typed, target: target) else {
            return
        }
        let startedUptime = ProcessInfo.processInfo.systemUptime
        var landed = false
        while Self.liveKeystrokeMayStillBeInFlight(
            postedAtUptime: lastLiveKeystrokeUptime,
            nowUptime: ProcessInfo.processInfo.systemUptime
        ) {
            Thread.sleep(forTimeInterval: Self.liveKeystrokeSettlePollInterval)
            // Only the pointer counters can end the wait early. They are written by the
            // WindowServer and can be read while this thread sleeps; the keyboard counter
            // is no use, because our own keystroke is what is being waited for and it
            // moves that counter. The anchor comparison is kept, but it cannot see an app
            // switch or a foreign key from in here: the frontmost app and the tap's
            // last-input time are both refreshed by the run loop this is blocking. The
            // proofs the caller runs after the wait are what decide.
            guard injectionAnchor == currentAnchor(),
                  Self.pointerInputStayedUnchanged(
                    since: injectionPointerEpoch,
                    now: Self.currentLiveInjectionInputEpoch()
                  ) else { break }
            if TextInjector.matchesInjectedTextAtOriginalSelection(typed, target: target) {
                landed = true
                break
            }
        }
        let waitedMs = Int(((ProcessInfo.processInfo.systemUptime - startedUptime) * 1000).rounded())
        trace("final_settle_wait", fields: ["landed": String(landed), "waitedMs": String(waitedMs)])
        // `notice`, so `log show` still has it hours later: this line is the measurement
        // of whether the window is long enough.
        log.notice("waited \(waitedMs) ms for the last live keystroke to land: \(landed)")
    }

    /// The rule `finish` applies to a sentence that was never typed live: same app,
    /// and not this one. `TextInjector.paste` re-proves the app before it writes.
    static func untypedFinalMayPasteAtCaret(
        typedIsEmpty: Bool,
        targetPID: pid_t?,
        ownPID: pid_t,
        frontmostPID: pid_t?
    ) -> Bool {
        guard typedIsEmpty, let targetPID, targetPID != ownPID else { return false }
        return targetPID == frontmostPID
    }

    /// Runs only after the pasteboard and keyboard events are ready. Preparation
    /// can block; the last input/ownership check must follow it, not precede it.
    private func multilineReplacementIsAuthorized(typed: String, targetPID: pid_t) -> Bool {
        let epoch = Self.currentLiveInjectionInputEpoch()
        guard !injectionAbandoned,
              let anchor = injectionAnchor,
              anchor.processIdentifier == targetPID,
              anchor == currentAnchor(),
              injectionTarget.map(TextInjector.targetIsStillFocused) ?? true else { return false }
        func textProof() -> Bool? {
            if let target = injectionTarget, target.selection != nil {
                return TextInjector.matchesInjectedTextAtOriginalSelection(typed, target: target)
            }
            return TextInjector.matchesTextImmediatelyBeforeCaret(typed, expectedProcessIdentifier: targetPID)
        }
        let first = textProof()
        guard Self.rewriteMayDelete(typedTextStillBeforeCaret: first,
            sameElementStillFocused: injectionTarget.flatMap { TextInjector.focusedElementMatches($0.element) }) else {
            return false
        }
        let second = first == nil ? nil : textProof()
        trace("multiline_replacement_proof", fields: [
            "first": first.map { String($0) } ?? "unknown",
            "second": second.map { String($0) } ?? "unknown"
        ])
        guard Self.rewriteMayStillDelete(firstTextProof: first, recheckedTextProof: second,
            sameElementStillFocused: injectionTarget.flatMap { TextInjector.focusedElementMatches($0.element) }) else {
            return false
        }
        return destructiveWriteIsStillAuthorized(epochBeforeAXWork: epoch)
    }

    static func commonPrefixLength(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        var left = lhs.startIndex
        var right = rhs.startIndex
        while left < lhs.endIndex, right < rhs.endIndex, lhs[left] == rhs[right] {
            count += 1
            left = lhs.index(after: left)
            right = rhs.index(after: right)
        }
        return count
    }

    private func normalize(_ text: String) -> String {
        var result = text
        while let last = result.last, last.isWhitespace || last.isNewline {
            result.removeLast()
        }
        return Self.normalizeLeadingSpace(result)
    }

    /// We cannot see what sits before the caret, so language is the best signal for
    /// whether the service's habitual leading space is load-bearing: Latin text
    /// needs it (dictating "world" right after "Hello" must not produce
    /// "Helloworld"), CJK never does. Kept as exactly one space when kept.
    static func normalizeLeadingSpace(_ text: String) -> String {
        let stripped = String(text.drop(while: { $0 == " " || $0 == "\t" }))
        guard stripped.count < text.count else { return text }
        if let first = stripped.first, first.isASCII, first.isLetter || first.isNumber {
            return " " + stripped
        }
        return stripped
    }

    private func handleFailure(_ message: String) {
        // Error descriptions can contain remote payloads; keep only pipeline state.
        trace("utterance_failed", texts: ["typed": injectedText])
        DictationDiagnostics.end(reason: "failure")
        log.error("dictation failed: \(message)")
        let displayMessage = captureInterruptionNotice ?? Self.friendlyMessage(message)
        captureInterruptionNotice = nil
        cancelPolish()
        // Only stop capture when no next dictation is using the pipeline. It may be
        // queued (`startWhenSettled`), or still speculative — armed while this
        // utterance was finalizing, not yet past the long-press threshold. A gesture
        // during `.recording` is this utterance's own; that one does stop.
        let nextGestureOwnsAudio = startWhenSettled
            || (phase == .finalizing && hotKey.isGestureActive)
        if !nextGestureOwnsAudio {
            gestureOwnsCapture = false
            audio.stop()
            gestureCaptureGeneration = nil
        }
        stopMaxDurationTimer()
        partialText = ""
        accumulatedPartial = ""
        injectedText = ""
        lastLiveKeystrokeUptime = nil
        liveInjectionSuppressed = false
        liveInjectionRetryNotBeforeUptime = nil
        liveInjectionRecoveryAttempts = 0
        pendingLiveInjectionTarget = nil
        previousPartialSnapshot = ""
        pendingRawText = nil
        utteranceRoute = nil
        injectionTarget = nil
        utteranceIsRehearsal = false
        showError(displayMessage, wordless: Self.failureIsWordless(displayMessage))
        let epoch = errorEpoch

        // Do not strand a dictation queued behind the one that just failed — but
        // drain the queue only after the error has been on screen for a beat.
        // Draining synchronously would flip the phase away in the same frame, and
        // with a non-live model the failed sentence would vanish without any trace
        // at all: no text, no history entry, no visible error.
        if startWhenSettled {
            deferredStartTimer?.invalidate()
            deferredStartTimer = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.errorEpoch == epoch else { return }
                    self.startDeferredIfPending()
                }
            }
        }
    }

    /// Says once that cleanup is failing for a reason that will keep failing.
    ///
    /// Deliberately *not* on the failure path: the sentence itself was delivered,
    /// just un-tidied, so this reuses the error pill only as a place to put words.
    /// It runs after `finish`, so nothing about the transcript depends on it.
    private func reportPolishFailure(_ message: String) {
        let display = "整理没生效：\(Self.friendlyMessage(message))"
        guard reportedPolishNotice != display else { return }
        reportedPolishNotice = display
        log.error("cleanup is failing persistently: \(message, privacy: .public)")
        showError(display)
    }

    /// Puts an error on the HUD and schedules its dismissal. Every `.error` phase
    /// must be set through here (or `handleFailure`) — a bare `phase = .error(...)`
    /// assignment never auto-dismisses, leaving the error pill and the menu-bar
    /// warning icon up until the next key press.
    private func showError(_ display: String, wordless: Bool = false) {
        lastError = display
        lastErrorAt = Date()
        lastErrorIsWordless = wordless
        phase = .error(display)
        errorEpoch += 1
        let epoch = errorEpoch

        // Fall back to idle so the next press works normally. Epoch-guarded so a
        // newer error is not dismissed early by this error's timer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.errorEpoch == epoch, self.isErrorPhase else { return }
                self.phase = .idle
            }
        }
    }

    /// The engine failed to start or died mid-capture (device unplugged, restart
    /// failed). No more audio is coming — fail the utterance visibly instead of
    /// letting a half-recorded sentence commit as if it were complete, or letting
    /// the HUD show a recording that is not happening.
    private func handleCaptureFailure(generation: UInt64) {
        guard generation == gestureCaptureGeneration else {
            log.info("ignoring capture failure from an older gesture")
            return
        }
        if phase == .arming || phase == .recording {
            gestureOwnsCapture = false
            gestureCaptureGeneration = nil
            client.cancelUtterance()
            audio.stop()
            handleFailure("麦克风不可用，录音已中断")
            return
        }
        // The next-gesture window opens at `.armed`, before the long press confirms
        // and sets `startWhenSettled` — a capture death during `.finalizing` with a
        // live gesture is that next sentence dying, in either half of the window.
        if hotKey.isGestureActive, startWhenSettled || phase == .finalizing {
            // The next sentence is being spoken into a pre-roll that just died.
            // Stop the dead capture and remember to surface the failure once the
            // utterance in flight settles — enqueueing the truncated audio would
            // silently lose the rest of the sentence.
            audio.stop()
            gestureOwnsCapture = false
            gestureCaptureGeneration = nil
            queuedGestureFailureMessage = "麦克风不可用，录音已中断"
            log.error("capture died while a queued dictation was being spoken")
            return
        }
        if gestureOwnsCapture {
            gestureOwnsCapture = false
            gestureCaptureGeneration = nil
            audio.stop()
            handleFailure("麦克风不可用，录音已中断")
            return
        }
        // A speculative capture died with nothing depending on it; the frozen queue
        // segments are safe, and the next gesture retries the engine from scratch.
        log.warning("capture failed outside an active recording; ignoring")
    }

    /// Whether a failure has anything worth saying to the person who just spoke.
    ///
    /// Some do: a token that was never set, a permission that was never granted, an
    /// account out of credit. Those keep failing the same way until someone acts, and
    /// the words are the only way to know what to act on.
    ///
    /// These do not. The provider took the audio and never answered it, the transcript
    /// never arrived, the press was too short to carry a sentence — the only available
    /// response is to say it again, and reading a line about a service that is already
    /// fine by the time you finish reading changes nothing. They get the same gesture
    /// as the others without the words. The sentence itself is not lost: it stays in
    /// `lastError` and the menu bar shows it for anyone who goes looking.
    ///
    /// Takes the display message, so it is matched against the Chinese the user would
    /// have read rather than whatever the provider happened to send.
    static func failureIsWordless(_ display: String) -> Bool {
        // Not a failure of dictation at all — the sentence was delivered, and the
        // notice is about what did not happen to it afterwards. Never wordless: it
        // is reported once and only once, so a silent one would never be seen.
        guard !display.hasPrefix("整理没生效") else { return false }
        let wordless = [
            // Relay, when Gemini takes a committed turn and never answers it.
            "没有及时返回转写结果",
            // Ours, when a transcript never arrives — for this sentence or the one
            // this sentence is queued behind.
            "转写结果超时",
            "录音太短",
        ]
        return wordless.contains { display.localizedCaseInsensitiveContains($0) }
    }

    /// The UI is all-Chinese; translate the server errors people actually hit.
    /// Also used by the menu bar and settings pane for connection failures.
    static func friendlyMessage(_ message: String) -> String {
        // Already Chinese — our own messages ("还没有设置设备 Token") or ones framed
        // like "连接中断：…". Matching English keywords against them would
        // mistranslate exactly those.
        guard message.range(of: "\\p{Han}", options: .regularExpression) == nil else {
            return message
        }
        if message.localizedCaseInsensitiveContains("buffer too small") {
            return "录音太短，没有听到内容"
        }
        if message.localizedCaseInsensitiveContains("api key")
            || message.localizedCaseInsensitiveContains("authentication")
            || message.localizedCaseInsensitiveContains("unauthorized") {
            return "API Key 无效或没有权限"
        }
        if message.localizedCaseInsensitiveContains("quota")
            || message.localizedCaseInsensitiveContains("billing")
            || message.localizedCaseInsensitiveContains("insufficient") {
            return "OpenAI 额度不足，去检查账单"
        }
        if message.localizedCaseInsensitiveContains("rate limit") {
            return "请求太频繁，稍等几秒再试"
        }
        // Seen for real: the proxy only covers TCP, so a request that got upgraded
        // to HTTP/3 leaves over un-proxied UDP and arrives from an IP OpenAI blocks.
        // Same host, same key — transcription's WebSocket is TCP and stays fine,
        // which is exactly why this is worth naming rather than calling it a network
        // error.
        if message.localizedCaseInsensitiveContains("country, region, or territory")
            || message.localizedCaseInsensitiveContains("unsupported_country") {
            return "OpenAI 不支持这个地区"
        }
        return message
    }

    private var isErrorPhase: Bool {
        if case .error = phase { return true }
        return false
    }
}

extension DictationController.Phase {
    var isBusy: Bool {
        self == .recording || self == .finalizing
    }
}

extension String {
    /// Used to decide whether a rewrite is worth the visible churn.
    var ignoringWhitespace: String {
        filter { !$0.isWhitespace }
    }
}
