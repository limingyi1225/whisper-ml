import AppKit
import ApplicationServices
import CoreFoundation
import Foundation
import Testing
@testable import DictationKit
@testable import Whisper

@Suite struct DictationRuntimeRegressionTests {
    @Test func controllerBackstopNeverPreemptsTheClientsDynamicDeadline() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)

        #expect(DictationController.deferredBackstopDelay(
            clientDeadline: now.addingTimeInterval(80),
            now: now
        ) == 81)
        #expect(DictationController.deferredBackstopDelay(
            clientDeadline: now.addingTimeInterval(5),
            now: now
        ) == 30)
        #expect(DictationController.deferredBackstopDelay(
            clientDeadline: nil,
            now: now
        ) == 30)
    }

    @Test func remoteUploadAllowanceSurvivesLocalWebSocketSendCompletion() {
        let twoMinutesOfPCM = AudioCapture.bytesPerSecond * 120
        let beforeRemoteCommit = RealtimeClient.responseTimeoutInterval(
            rawAudioBytes: twoMinutesOfPCM,
            remoteUploadAcknowledged: false
        )
        let afterRemoteCommit = RealtimeClient.responseTimeoutInterval(
            rawAudioBytes: twoMinutesOfPCM,
            remoteUploadAcknowledged: true
        )

        #expect(abs(afterRemoteCommit - 80) < 0.001)
        #expect(abs(beforeRemoteCommit - 156.8) < 0.001)
        #expect(beforeRemoteCommit > afterRemoteCommit)
    }

    @Test func frozenSelectionOnlyAcceptsTheExpectedSyntheticCaretAdvance() {
        let snapshot = CFRange(location: 12, length: 4)

        #expect(TextInjector.selectionMatches(
            snapshot: snapshot,
            current: snapshot,
            insertedUTF16Count: 0
        ))
        #expect(TextInjector.selectionMatches(
            snapshot: snapshot,
            current: CFRange(location: 17, length: 0),
            insertedUTF16Count: 5
        ))
        #expect(!TextInjector.selectionMatches(
            snapshot: snapshot,
            current: CFRange(location: 18, length: 0),
            insertedUTF16Count: 5
        ))
        #expect(!TextInjector.selectionMatches(
            snapshot: snapshot,
            current: CFRange(location: 17, length: 1),
            insertedUTF16Count: 5
        ))
        #expect(!TextInjector.selectionMatches(
            snapshot: snapshot,
            current: snapshot,
            insertedUTF16Count: -1
        ))
    }

    @Test func opaqueEditorsKeepElementProofButNeverInventRangeProof() {
        let snapshot = CFRange(location: 4, length: 0)

        #expect(TextInjector.selectionProof(
            snapshot: nil,
            current: nil,
            insertedUTF16Count: 0
        ) == nil)
        #expect(TextInjector.selectionProof(
            snapshot: snapshot,
            current: nil,
            insertedUTF16Count: 0
        ) == false)
    }

    @Test func malformedFocusedAXValuesFailClosedBeforeConversion() {
        let malformed = "not an accessibility element" as CFString
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)

        #expect(TextInjector.checkedAXElement(from: malformed) == nil)
        #expect(TextInjector.checkedAXElement(from: application) != nil)
    }

    /// Targeting the wrong same-app control leaks speech, so an element the system
    /// names *instead of* ours stops live typing. Naming nothing at all is not that
    /// claim: whole classes of editors never publish a focused element, and refusing
    /// them bought no safety the anchor was not already providing.
    @Test func onlyAContradictedFieldStopsLiveDeltas() {
        #expect(DictationController.canContinueLiveInjection(
            anchorUnchanged: true,
            exactElementFocused: nil
        ))
        #expect(DictationController.canContinueLiveInjection(
            anchorUnchanged: true,
            exactElementFocused: true
        ))
        #expect(!DictationController.canContinueLiveInjection(
            anchorUnchanged: true,
            exactElementFocused: false
        ))
        // The anchor is the one input with no third state, and it still governs.
        #expect(!DictationController.canContinueLiveInjection(
            anchorUnchanged: false,
            exactElementFocused: nil
        ))
        #expect(!DictationController.canContinueLiveInjection(
            anchorUnchanged: false,
            exactElementFocused: true
        ))
    }

    /// A cold AX tree may answer nil on the first utterance after relaunch. That answer
    /// delays live typing; it must not become a permanent per-utterance latch while no
    /// text has been emitted. The retry remains bounded and loses authority immediately
    /// after any mutation or anchor change.
    @Test func unpublishedFirstFieldCanRetryOnlyBeforeAnyMutation() {
        let firstReadUptime: TimeInterval = 1_000
        let retryDeadlineUptime = firstReadUptime + 0.35

        #expect(DictationController.shouldRetryLiveInjectionEvidence(
            hasLiveMutation: false,
            anchorUnchanged: true,
            nowUptime: firstReadUptime,
            retryNotBeforeUptime: nil,
            recoveryAttempts: 0
        ))
        #expect(!DictationController.shouldRetryLiveInjectionEvidence(
            hasLiveMutation: false,
            anchorUnchanged: true,
            nowUptime: firstReadUptime + 0.34,
            retryNotBeforeUptime: retryDeadlineUptime,
            recoveryAttempts: 1
        ))
        #expect(DictationController.shouldRetryLiveInjectionEvidence(
            hasLiveMutation: false,
            anchorUnchanged: true,
            nowUptime: retryDeadlineUptime,
            retryNotBeforeUptime: retryDeadlineUptime,
            recoveryAttempts: 1
        ))
        #expect(!DictationController.shouldRetryLiveInjectionEvidence(
            hasLiveMutation: true,
            anchorUnchanged: true,
            nowUptime: retryDeadlineUptime,
            retryNotBeforeUptime: nil,
            recoveryAttempts: 0
        ))
        #expect(!DictationController.shouldRetryLiveInjectionEvidence(
            hasLiveMutation: false,
            anchorUnchanged: false,
            nowUptime: retryDeadlineUptime,
            retryNotBeforeUptime: nil,
            recoveryAttempts: 0
        ))
        #expect(DictationController.shouldRetryLiveInjectionEvidence(
            hasLiveMutation: false,
            anchorUnchanged: true,
            nowUptime: retryDeadlineUptime,
            retryNotBeforeUptime: retryDeadlineUptime,
            recoveryAttempts: DictationController.maximumLiveInjectionRecoveryAttempts - 1
        ))
        #expect(!DictationController.shouldRetryLiveInjectionEvidence(
            hasLiveMutation: false,
            anchorUnchanged: true,
            nowUptime: retryDeadlineUptime,
            retryNotBeforeUptime: retryDeadlineUptime,
            recoveryAttempts: DictationController.maximumLiveInjectionRecoveryAttempts
        ))
        #expect(DictationController.shouldConfirmStagedLiveInjectionTarget(
            hasStagedTarget: true,
            hasLiveMutation: false,
            anchorUnchanged: true,
            nowUptime: retryDeadlineUptime,
            retryNotBeforeUptime: retryDeadlineUptime
        ))
        #expect(!DictationController.shouldConfirmStagedLiveInjectionTarget(
            hasStagedTarget: true,
            hasLiveMutation: false,
            anchorUnchanged: false,
            nowUptime: retryDeadlineUptime,
            retryNotBeforeUptime: retryDeadlineUptime
        ))

        // A slow AX probe must not consume its own cooldown. The deadline is measured
        // from completion, so another interim immediately after a 700 ms probe waits.
        let slowProbeFinishedUptime = firstReadUptime + 0.7
        let postProbeDeadline = DictationController.liveInjectionRetryDeadline(
            afterProbeAt: slowProbeFinishedUptime
        )
        #expect(postProbeDeadline == slowProbeFinishedUptime + 0.35)
        #expect(!DictationController.shouldRetryLiveInjectionEvidence(
            hasLiveMutation: false,
            anchorUnchanged: true,
            nowUptime: slowProbeFinishedUptime + 0.01,
            retryNotBeforeUptime: postProbeDeadline,
            recoveryAttempts: 1
        ))

        // A candidate found during the current blocking AX probe is only staged. It
        // becomes writable after a later probe proves the same saved object still owns
        // focus and the frozen input anchor has not observed foreign input.
        #expect(!DictationController.mayAdoptRecoveredLiveInjectionTarget(
            wasStagedBeforeCurrentProbe: false,
            anchorUnchanged: true,
            exactElementFocused: true
        ))
        #expect(DictationController.mayAdoptRecoveredLiveInjectionTarget(
            wasStagedBeforeCurrentProbe: true,
            anchorUnchanged: true,
            exactElementFocused: true
        ))
        #expect(!DictationController.mayAdoptRecoveredLiveInjectionTarget(
            wasStagedBeforeCurrentProbe: true,
            anchorUnchanged: false,
            exactElementFocused: true
        ))
        #expect(!DictationController.mayAdoptRecoveredLiveInjectionTarget(
            wasStagedBeforeCurrentProbe: true,
            anchorUnchanged: true,
            exactElementFocused: nil
        ))

        let unchangedInput = DictationController.LiveInjectionInputEpoch(
            keyDown: 10,
            leftMouseDown: 20,
            rightMouseDown: 30,
            otherMouseDown: 40
        )
        #expect(DictationController.liveInjectionInputStayedUnchanged(
            before: unchangedInput,
            after: unchangedInput
        ))
        #expect(!DictationController.liveInjectionInputStayedUnchanged(
            before: unchangedInput,
            after: .init(
                keyDown: 10,
                leftMouseDown: 21,
                rightMouseDown: 30,
                otherMouseDown: 40
            )
        ))
        // A `CFEqual` mismatch before any synthetic text, with the app and the input
        // counters both unmoved, stops live typing but must never revoke the final
        // paste: that is the difference between the sentence arriving and the user
        // being handed a clipboard to paste by hand. Whether the gesture-start capture
        // happened to succeed does not change that.
        #expect(DictationController.focusMismatchMayDeferToFinalPaste(
            hasLiveMutation: false,
            anchorUnchanged: true,
            inputEpochUnchanged: true,
            exactElementFocused: false
        ))
        #expect(!DictationController.focusMismatchMayDeferToFinalPaste(
            hasLiveMutation: true,
            anchorUnchanged: true,
            inputEpochUnchanged: true,
            exactElementFocused: false
        ))
        #expect(!DictationController.focusMismatchMayDeferToFinalPaste(
            hasLiveMutation: false,
            anchorUnchanged: true,
            inputEpochUnchanged: false,
            exactElementFocused: false
        ))
        #expect(!DictationController.focusMismatchMayDeferToFinalPaste(
            hasLiveMutation: false,
            anchorUnchanged: false,
            inputEpochUnchanged: true,
            exactElementFocused: false
        ))
        // Absence still means "look again later", not "focus moved".
        #expect(!DictationController.focusMismatchMayDeferToFinalPaste(
            hasLiveMutation: false,
            anchorUnchanged: true,
            inputEpochUnchanged: true,
            exactElementFocused: nil
        ))
    }

    /// Focus identity cannot prove which text Backspace will consume, so a document
    /// that answers at all outranks it in both directions — including the `false` that
    /// catches an app which transformed our keystrokes. Only when the control publishes
    /// no range does the element term decide, and there its own silence is not denial:
    /// refusing would leave the uncorrected live text on screen and strand the corrected
    /// sentence on the clipboard. The count deleted never exceeds what we typed.
    @Test func aRewriteDeletesOnTextProofOrUncontradictedIdentity() {
        for element in [nil, true, false] as [Bool?] {
            #expect(!DictationController.rewriteMayDelete(
                typedTextStillBeforeCaret: false,
                sameElementStillFocused: element
            ))
            #expect(DictationController.rewriteMayDelete(
                typedTextStillBeforeCaret: true,
                sameElementStillFocused: element
            ))
        }
        #expect(DictationController.rewriteMayDelete(
            typedTextStillBeforeCaret: nil,
            sameElementStillFocused: nil
        ))
        #expect(DictationController.rewriteMayDelete(
            typedTextStillBeforeCaret: nil,
            sameElementStillFocused: true
        ))
        #expect(!DictationController.rewriteMayDelete(
            typedTextStillBeforeCaret: nil,
            sameElementStillFocused: false
        ))
    }

    /// A stale first proof must not survive an inconclusive second read immediately
    /// before Backspace.
    @Test func bothDocumentReadsMustPositivelyAuthorizeDeletion() {
        for element in [nil, true, false] as [Bool?] {
            #expect(!DictationController.rewriteMayStillDelete(
                firstTextProof: true, recheckedTextProof: nil, sameElementStillFocused: element
            ))
            #expect(DictationController.rewriteMayStillDelete(
                firstTextProof: true, recheckedTextProof: true, sameElementStillFocused: element
            ))
        }
        #expect(!DictationController.rewriteMayStillDelete(
            firstTextProof: true, recheckedTextProof: false, sameElementStillFocused: true
        ))
        // A control with no range answers nil twice, and is not asked a third time.
        #expect(DictationController.rewriteMayStillDelete(
            firstTextProof: nil, recheckedTextProof: nil, sameElementStillFocused: nil
        ))
        #expect(!DictationController.rewriteMayStillDelete(
            firstTextProof: nil, recheckedTextProof: nil, sameElementStillFocused: false
        ))

        // With a text proof in hand the element term is never evaluated: it cannot
        // strengthen text ownership and costs a blocking cross-process message on the
        // main run loop.
        var elementReads = 0
        _ = DictationController.rewriteMayStillDelete(
            firstTextProof: true,
            recheckedTextProof: nil,
            sameElementStillFocused: { elementReads += 1; return false }()
        )
        #expect(elementReads == 0)
    }

    /// `elementIsStillFocused` answers one question with two very different failures
    /// folded together, and the destructive path used to consume it that way. An
    /// Electron or WebView target publishes no focused element at all — that is the
    /// norm — and reading it as "focus moved" is the exact shape of the bug that broke
    /// cleanup three times.
    @Test func anUnpublishedFocusIsNotADifferentFocus() throws {
        let unrelated = AXUIElementCreateApplication(
            try #require(NSWorkspace.shared.frontmostApplication?.processIdentifier) &+ 10_000
        )
        let pid = try #require(NSWorkspace.shared.frontmostApplication?.processIdentifier)
        let other = AXUIElementCreateApplication(pid &+ 20_000)

        // The comparison. A *separately created* element for the same target is the
        // case that matters: the live query always hands back a fresh object, never the
        // pointer captured at the start of the utterance, so comparing by pointer
        // identity instead of CFEqual would answer false for the correct field every
        // single time. Passing one object as both arguments cannot tell those apart.
        let sameTargetAgain = AXUIElementCreateApplication(pid &+ 10_000)
        #expect(TextInjector.focusedElementVerdict(focused: sameTargetAgain, expected: unrelated) == true)
        #expect(TextInjector.focusedElementVerdict(focused: other, expected: unrelated) == false)
        #expect(TextInjector.focusedElementVerdict(focused: nil, expected: unrelated) == nil)

        // And the branch that decides what an AX *failure* means, which is the one this
        // rule keeps getting inverted on. No test can make the running system stop
        // publishing a focused element, so the query's own failure handling has to be
        // reachable separately or it goes unchecked — a mutant returning `false` here
        // breaks cleanup in every Electron target and passes everything else.
        #expect(TextInjector.focusedElementResult(
            status: .cannotComplete, value: nil, expected: unrelated) == nil)
        #expect(TextInjector.focusedElementResult(
            status: .noValue, value: nil, expected: unrelated) == nil)
        #expect(TextInjector.focusedElementResult(
            status: .success, value: nil, expected: unrelated) == nil)
        #expect(TextInjector.focusedElementResult(
            status: .success, value: sameTargetAgain, expected: unrelated) == true)
        #expect(TextInjector.focusedElementResult(
            status: .success, value: other, expected: unrelated) == false)

        // An application element is never the focused *text* element, so the live query
        // is either nil or false — never true.
        #expect(TextInjector.focusedElementMatches(unrelated) != true)
    }

    /// A paste with no AX target at all is still a paste. Requiring one sent whole
    /// classes of editors' transcripts to the clipboard on every single sentence.
    @Test func aPasteWithNoAccessibilityTargetStillGoesToTheApp() throws {
        let frontmost = try #require(NSWorkspace.shared.frontmostApplication?.processIdentifier)
        #expect(TextInjector.targetIsUnmoved(nil, targetPID: frontmost))
        // The app identity is the part that must hold.
        #expect(!TextInjector.targetIsUnmoved(nil, targetPID: frontmost &+ 10_000))
    }

    /// `nil` and `false` are different answers and the distinction has to survive the
    /// helper every caller reads it through.
    @Test func aRangeNobodyPublishedIsNotARangeThatMoved() {
        let here = CFRange(location: 4, length: 0)
        #expect(TextInjector.selectionProof(
            snapshot: nil, current: here, insertedUTF16Count: 0
        ) == nil)
        #expect(TextInjector.selectionProof(
            snapshot: here, current: nil, insertedUTF16Count: 0
        ) == false)
        #expect(TextInjector.selectionProof(
            snapshot: here, current: here, insertedUTF16Count: 0
        ) == true)
    }

    @Test func shortChinesePromptCannotBecomeAnEnglishAnswer() {
        let polisher = TranscriptPolisher()

        #expect(!polisher.isPlausible("I am an AI.", from: "请问你是谁"))
        #expect(!polisher.isPlausible("AI", from: "你是谁"))
        #expect(!polisher.isPlausible("Meeting", from: "开会"))
        #expect(polisher.isPlausible("Kevin", from: "凯文"))
        #expect(polisher.isPlausible("Peter", from: "彼得", vocabulary: ["Peter"]))
        #expect(polisher.isPlausible("Kevin 和 Amy 明天过来", from: "凯文和艾米明天过来"))
    }

    @Test func rehearsalIdentityIsDecidedFromTheCapturedUtterance() {
        #expect(DictationController.isRehearsal(hasTarget: false, isRehearsing: true))
        #expect(!DictationController.isRehearsal(hasTarget: true, isRehearsing: true))
        #expect(!DictationController.isRehearsal(hasTarget: false, isRehearsing: false))
    }

    @Test func queuedRehearsalStaysFrozenIfTheGuideClosesBeforeKeyUp() {
        let frozenWhileLongPressWasConfirmed = DictationController.QueuedGestureIdentity(
            anchor: nil,
            target: nil,
            isRehearsal: true
        )
        let isRehearsingWhenKeyIsReleased = false

        #expect(DictationController.rehearsalAtQueuedRelease(
            frozenWhileLongPressWasConfirmed
        ))
        #expect(DictationController.rehearsalAtQueuedRelease(
            frozenWhileLongPressWasConfirmed
        ) != isRehearsingWhenKeyIsReleased)
    }

    @Test func previousSettlingBeforeQueuedKeyUpPromotesFrozenIdentityAndPrefix() {
        let originalField = DictationController.InjectionAnchor(
            processIdentifier: 101,
            lastForeignInputAt: Date(timeIntervalSinceReferenceDate: 10)
        )
        let focusAfterPreviousSettles = DictationController.InjectionAnchor(
            processIdentifier: 202,
            lastForeignInputAt: Date(timeIntervalSinceReferenceDate: 20)
        )
        let originalElement = AXUIElementCreateApplication(101)
        let originalTarget = TextInjectionTarget(
            element: originalElement,
            processIdentifier: 101,
            selection: CFRange(location: 7, length: 0),
            writeEpoch: 0
        )
        let frozenFieldIdentity = DictationController.QueuedGestureIdentity(
            anchor: originalField,
            target: originalTarget,
            isRehearsal: false
        )

        let fieldDisposition = DictationController.deferredGestureDisposition(
            isGestureActive: true,
            frozenIdentity: frozenFieldIdentity
        )
        guard case .startRecording(.promoteCapturedPrefix(let promotedFieldIdentity)) = fieldDisposition else {
            Issue.record("a confirmed queued long press must promote its captured prefix")
            return
        }
        #expect(promotedFieldIdentity.anchor == originalField)
        #expect(promotedFieldIdentity.anchor != focusAfterPreviousSettles)
        #expect(promotedFieldIdentity.target?.processIdentifier == 101)
        #expect(promotedFieldIdentity.target.map {
            CFEqual($0.element, originalElement)
        } == true)
        #expect(promotedFieldIdentity.target?.selection?.location == 7)
        #expect(!promotedFieldIdentity.isRehearsal)

        let frozenRehearsalIdentity = DictationController.QueuedGestureIdentity(
            anchor: nil,
            target: nil,
            isRehearsal: true
        )
        let guideIsRehearsingAfterPreviousSettles = false
        let rehearsalDisposition = DictationController.deferredGestureDisposition(
            isGestureActive: true,
            frozenIdentity: frozenRehearsalIdentity
        )
        guard case .startRecording(.promoteCapturedPrefix(let promotedRehearsal)) = rehearsalDisposition else {
            Issue.record("a queued rehearsal must promote its captured prefix")
            return
        }
        #expect(promotedRehearsal.isRehearsal)
        #expect(promotedRehearsal.isRehearsal != guideIsRehearsingAfterPreviousSettles)

        // A press that has not yet crossed the long-press threshold is not promoted
        // merely because the utterance ahead of it happened to settle first.
        guard case .awaitingLongPress = DictationController.deferredGestureDisposition(
            isGestureActive: true,
            frozenIdentity: nil
        ) else {
            Issue.record("an unconfirmed press must keep waiting for the long-press threshold")
            return
        }
    }

    @Test func monitoringLossPreservesQueuedPrefixWhilePreviousFailureIsDisplayed() {
        #expect(DictationController.shouldPreserveInterruptedQueuedGesture(
            phase: .error("上一句失败"),
            startWhenSettled: true,
            gestureOwnsCapture: true,
            hasFrozenIdentity: true
        ))
        #expect(DictationController.shouldPreserveInterruptedQueuedGesture(
            phase: .idle,
            startWhenSettled: true,
            gestureOwnsCapture: true,
            hasFrozenIdentity: true
        ))
        #expect(!DictationController.shouldPreserveInterruptedQueuedGesture(
            phase: .error("上一句失败"),
            startWhenSettled: true,
            gestureOwnsCapture: true,
            hasFrozenIdentity: false
        ))
    }

    /// Measured 2026-11-21: three sentences in a row were 4–5 s of audio with every
    /// sample at zero. The provider never answers that, the relay times out after five
    /// seconds, and the timeout is a wordless failure — so nothing ever said "microphone".
    @Test func aCaptureThatNeverLeavesZeroIsADeadMicrophoneNotAQuietSpeaker() {
        let second = AudioCapture.bytesPerSecond
        #expect(!DictationController.pcm16HasSignal(Data(count: second)))

        // One count either side of zero is a converter rounding, not a voice.
        var rounding = Data(count: 8)
        rounding[0] = 0x01
        rounding[2] = 0xFF
        rounding[3] = 0xFF
        #expect(!DictationController.pcm16HasSignal(rounding))

        // A quiet room is still a room.
        var quietRoom = Data(count: 8)
        quietRoom[4] = 0x03
        #expect(DictationController.pcm16HasSignal(quietRoom))
        var negative = Data(count: 8)
        negative[6] = 0xFD
        negative[7] = 0xFF
        #expect(DictationController.pcm16HasSignal(negative))

        // A trailing odd byte is not a sample, and a slice is not sample-aligned.
        #expect(!DictationController.pcm16HasSignal(Data([0, 0, 7])))
        #expect(!DictationController.pcm16HasSignal(Data([9, 0, 0, 0, 0]).dropFirst()))
        #expect(DictationController.pcm16HasSignal(Data([0, 9, 0, 0, 0]).dropFirst()))

        #expect(DictationController.captureWasDigitalSilence(
            audioBytes: second,
            heardSignal: false
        ))
        #expect(DictationController.captureWasDigitalSilence(
            audioBytes: second * 5,
            heardSignal: false
        ))
        // An input still waking up delivers zeros too; a brief press is not proof.
        #expect(!DictationController.captureWasDigitalSilence(
            audioBytes: second - 2,
            heardSignal: false
        ))
        #expect(!DictationController.captureWasDigitalSilence(
            audioBytes: second * 5,
            heardSignal: true
        ))

        // The words are the whole point: this one must never collapse into the shake.
        let message = DictationController.silentMicrophoneMessage
        #expect(DictationController.friendlyMessage(message) == message)
        #expect(!DictationController.failureIsWordless(message))
    }

    /// Measured 2026-11-16: a click into the field 1.35 s after the key went down stopped
    /// live typing before it had typed anything, and the whole sentence then went to the
    /// clipboard with nothing on screen. With no text of ours to defend, the sentence
    /// follows the paste-mode rule instead.
    @Test func aSentenceThatWasNeverTypedLiveIsPastedWhereTheCaretIsNow() {
        #expect(DictationController.untypedFinalMayPasteAtCaret(
            typedIsEmpty: true,
            targetPID: 400,
            ownPID: 77,
            frontmostPID: 400
        ))
        // Text of ours is on screen: its position still has to be proven.
        #expect(!DictationController.untypedFinalMayPasteAtCaret(
            typedIsEmpty: false,
            targetPID: 400,
            ownPID: 77,
            frontmostPID: 400
        ))
        // The user left for another app, or there is no app at all.
        #expect(!DictationController.untypedFinalMayPasteAtCaret(
            typedIsEmpty: true,
            targetPID: 400,
            ownPID: 77,
            frontmostPID: 500
        ))
        #expect(!DictationController.untypedFinalMayPasteAtCaret(
            typedIsEmpty: true,
            targetPID: 400,
            ownPID: 77,
            frontmostPID: nil
        ))
        #expect(!DictationController.untypedFinalMayPasteAtCaret(
            typedIsEmpty: true,
            targetPID: nil,
            ownPID: 77,
            frontmostPID: 400
        ))
        // Never into Whisper's own windows, exactly as paste mode refuses.
        #expect(!DictationController.untypedFinalMayPasteAtCaret(
            typedIsEmpty: true,
            targetPID: 77,
            ownPID: 77,
            frontmostPID: 77
        ))
    }

    @Test func aSentenceSentToTheClipboardSaysSoInWords() {
        let untyped = DictationController.clipboardFallbackNotice(hadLiveText: false)
        let partlyTyped = DictationController.clipboardFallbackNotice(hadLiveText: true)
        #expect(untyped.contains("⌘V"))
        // Part of the sentence is already on screen; pasting would repeat it.
        #expect(!partlyTyped.contains("⌘V"))
        #expect(untyped != partlyTyped)
        for notice in [untyped, partlyTyped] {
            #expect(!DictationController.failureIsWordless(notice))
            #expect(DictationController.friendlyMessage(notice) == notice)
        }
    }

    /// 2026-11-29 21:06:18, and twice more that week: five characters typed, nobody
    /// touching the keyboard, and the sixth partial stopped with "hardware input arrived
    /// while checking field identity". The key counter had gone 16256 → 16257 across a
    /// 2 ms AX query — the app's own fifth keystroke, posted 172 ms earlier and only
    /// then reported. The sentence went to the clipboard.
    @Test func ourOwnLateReportedKeystrokeIsNotTheUserTyping() {
        let before = DictationController.LiveInjectionInputEpoch(
            keyDown: 16_256,
            leftMouseDown: 4_247,
            rightMouseDown: 49,
            otherMouseDown: 0
        )
        let oneKeyLater = DictationController.LiveInjectionInputEpoch(
            keyDown: 16_257,
            leftMouseDown: 4_247,
            rightMouseDown: 49,
            otherMouseDown: 0
        )
        #expect(DictationController.liveInjectionInputStayedUnchanged(
            before: before,
            after: oneKeyLater,
            ownKeyDownsPossiblyUnreported: 1
        ))
        // With nothing of ours outstanding, the same movement is the user's.
        #expect(!DictationController.liveInjectionInputStayedUnchanged(
            before: before,
            after: oneKeyLater,
            ownKeyDownsPossiblyUnreported: 0
        ))
        // More key-downs than this app can account for is still somebody typing.
        #expect(!DictationController.liveInjectionInputStayedUnchanged(
            before: before,
            after: .init(keyDown: 16_258, leftMouseDown: 4_247, rightMouseDown: 49, otherMouseDown: 0),
            ownKeyDownsPossiblyUnreported: 1
        ))
        // This app never posts a click, so no allowance covers one.
        #expect(!DictationController.liveInjectionInputStayedUnchanged(
            before: before,
            after: .init(keyDown: 16_257, leftMouseDown: 4_248, rightMouseDown: 49, otherMouseDown: 0),
            ownKeyDownsPossiblyUnreported: 5
        ))
        // The counter is a 32-bit count since the WindowServer started and may wrap.
        #expect(DictationController.liveInjectionInputStayedUnchanged(
            before: .init(keyDown: .max, leftMouseDown: 1, rightMouseDown: 1, otherMouseDown: 1),
            after: .init(keyDown: 0, leftMouseDown: 1, rightMouseDown: 1, otherMouseDown: 1),
            ownKeyDownsPossiblyUnreported: 1
        ))
    }

    /// Measured the same day: a posted key-down reaches `counterForEventType` up to
    /// 474 ms later in the field, ~245 ms in a probe. One second covers both with room,
    /// and after it a keystroke of ours has been reported and can no longer excuse one.
    @Test func onlyOurRecentKeystrokesCanStillBeUnreported() {
        let posted: [TimeInterval] = [100.0, 100.4, 100.9, 101.2]
        #expect(TextInjector.ownKeyDownReportingWindow == 1.0)
        #expect(TextInjector.ownKeyDowns(postedAtUptimes: posted, possiblyUnreportedAt: 101.3) == 3)
        #expect(TextInjector.ownKeyDowns(postedAtUptimes: posted, possiblyUnreportedAt: 102.1) == 1)
        #expect(TextInjector.ownKeyDowns(postedAtUptimes: posted, possiblyUnreportedAt: 105) == 0)
        #expect(TextInjector.ownKeyDowns(postedAtUptimes: [], possiblyUnreportedAt: 105) == 0)
    }

    @Test func theReconnectAfterEachSentenceDoesNotLookLikeAnOutage() {
        typealias Status = RealtimeClient.Status
        func showsAtOnce(_ status: Status, shown: Status) -> Bool {
            DictationController.connectionStatusShowsImmediately(status, shown: shown)
        }
        // The session is retired after a sentence: 已连接 stays up while it reconnects,
        // through every state the client passes on the way.
        #expect(!showsAtOnce(.disconnected, shown: .ready))
        #expect(!showsAtOnce(.connecting, shown: .ready))
        #expect(!showsAtOnce(.failed("连接中断"), shown: .ready))
        // Ready is never held back — before the clock runs out or after a real outage.
        #expect(showsAtOnce(.ready, shown: .ready))
        #expect(showsAtOnce(.ready, shown: .connecting))
        #expect(showsAtOnce(.ready, shown: .failed("连接中断")))
        // An outage already on screen is followed live. In the guide someone has just
        // pasted a token and is waiting to learn whether it works.
        #expect(showsAtOnce(.connecting, shown: .disconnected))
        #expect(showsAtOnce(.failed("Token 无效"), shown: .connecting))
        // Longer than a healthy reconnect including the one-second backoff.
        #expect(DictationController.connectionOutageRevealDelay > 1.5)
    }
}
