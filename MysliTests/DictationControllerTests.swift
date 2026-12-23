import XCTest
import AppKit
@testable import Mysli

@MainActor
final class DictationControllerTests: XCTestCase {
    func testFinalPreparationPastesWithoutPolishing() async {
        let f = DictationFixture()
        f.finalText = PasteText("\n")!
        await f.enable()
        f.hold()
        await f.waitFor(.pasted)
        XCTAssertEqual(f.paste.texts.map(\.value), ["\n"])
        XCTAssertTrue(f.polisher.requests.isEmpty)
        XCTAssertEqual(f.controller.lastDictation?.heardText, "as heard")
        f.clock.advance(to: f.clock.now + 0.75)
        XCTAssertEqual(f.controller.presentation, .idle)
        f.controller.shutdown()
    }

    func testRevokedAccessAndShutdownDuringPasteStayDisabled() async {
        let f = DictationFixture()
        let cleanup = DictationTestGate<Void>()
        f.paste.gate = cleanup
        await f.enable()
        f.hold()
        await cleanup.waitUntilEntered()
        f.controller.setAccess(false)
        XCTAssertFalse(f.controller.canPasteLast)
        f.controller.shutDownForTermination()
        f.controller.setEnabled(true)
        XCTAssertEqual(f.controller.presentation, .disabled)
        XCTAssertTrue(f.speech.session.released)
        XCTAssertNil(f.keys.receive)
        cleanup.resume(())
        await f.paste.whenIdle()
        XCTAssertEqual(f.controller.presentation, .disabled)
    }
    func testMissingAccessRetainsModelAndGrantStartsInputWithoutReload() async {
        let f = DictationFixture()
        f.controller.setAccess(false)
        await f.enable()
        XCTAssertNil(f.keys.receive)
        XCTAssertFalse(f.speech.session.released)
        f.controller.receive(.pressed)
        XCTAssertEqual(f.controller.presentation, .idle)
        XCTAssertTrue(f.recorder.captures.isEmpty)
        f.controller.setAccess(true)
        f.keys.receive?(.pressed)
        XCTAssertEqual(f.controller.presentation, .listening(level: 0, warning: false, microphone: nil))
        f.controller.setAccess(false)
        XCTAssertEqual(f.controller.presentation, .idle)
        XCTAssertTrue(f.recorder.captures[0].cancelled)
        XCTAssertFalse(f.speech.session.released)
        f.controller.shutdown()
        XCTAssertTrue(f.speech.session.released)
    }
    func testReplayAvailabilitySeparatesStartupErrorFromReadyNoticeAndCleanup() async {
        let f = DictationFixture()
        XCTAssertFalse(f.controller.canPasteLast)
        await f.enable()
        f.paste.failure = DictationPasteError.write
        f.hold()
        await f.waitUntilDone()
        XCTAssertTrue(f.controller.canPasteLast)
        f.controller.setEnabled(false)
        f.keys.fails = true
        f.controller.setEnabled(true)
        await f.waitFor(.error(.shortcut))
        XCTAssertFalse(f.controller.canPasteLast)
        f.controller.setEnabled(false)
        f.keys.fails = false
        f.paste.failure = nil
        await f.enable()
        let gate = DictationTestGate<Void>()
        f.paste.gate = gate
        f.controller.pasteLastAgain()
        await gate.waitUntilEntered()
        f.controller.cancel()
        XCTAssertFalse(f.controller.canPasteLast)
        gate.resume(())
        await f.paste.whenIdle()
        XCTAssertTrue(f.controller.canPasteLast)
        f.controller.shutdown()
    }
    func testNoContentShowsNoSpeechUntilItExpiresAndKeepsLastDictation() async {
        let f = DictationFixture()
        await f.enable()
        f.hold()
        await f.waitFor(.pasted)
        let last = f.controller.lastDictation
        f.noContent = true
        f.speech.session.result = .text("um.")
        let completed = DictationTestGate<Void>()
        f.controller.onChange = {
            if [.idle, .error(.transcription), .noSpeech(microphone: nil)].contains(f.controller.presentation) { completed.resume(()) }
        }
        f.hold()
        await completed.value()
        f.controller.onChange = nil
        XCTAssertEqual(f.controller.presentation, .noSpeech(microphone: nil))
        XCTAssertEqual(f.controller.lastDictation, last)
        XCTAssertEqual(f.paste.texts.map(\.value), ["polished"])
        XCTAssertEqual(f.polisher.requests.count, 1)
        f.clock.advance(to: f.clock.now + 2)
        XCTAssertEqual(f.controller.presentation, .idle)
        f.controller.shutdown()
    }

    func testCaptureFailureCancelsItsHoldAndIgnoresAnOldFailure() async {
        let f = DictationFixture()
        await f.enable()
        f.controller.receive(.pressed)
        let oldFailure = f.recorder.failed
        oldFailure?(.device)
        XCTAssertEqual(f.controller.presentation, .error(.microphone))
        XCTAssertEqual(f.recorder.captures.map(\.cancelled), [true])
        f.clock.advance(to: 2)
        f.controller.receive(.pressed)
        oldFailure?(.device)
        XCTAssertEqual(f.controller.presentation, .listening(level: 0, warning: false, microphone: nil))
        XCTAssertEqual(f.recorder.captures.map(\.cancelled), [true, false])
        f.controller.shutdown()
    }
    func testDisableDuringUnavailableCallbackKeepsReleasedSessionDisabled() async {
        let f = DictationFixture()
        await f.enable()
        f.controller.receive(.pressed)
        var failurePresentations: [DictationPresentation] = []
        f.controller.onChange = {
            failurePresentations.append(f.controller.presentation)
            f.controller.onChange = nil
            f.controller.setEnabled(false)
        }
        f.controller.receive(.unavailable)
        XCTAssertEqual(failurePresentations, [.error(.shortcut)])
        XCTAssertEqual(f.controller.presentation, .disabled)
        XCTAssertTrue(f.speech.session.released)
        XCTAssertNil(f.keys.receive)
        XCTAssertEqual(f.recorder.captures.map(\.cancelled), [true])
        f.clock.advance(to: 2)
        XCTAssertEqual(f.controller.presentation, .disabled)
    }

    func testEscapeRegistrationFailurePreventsCaptureAndLostKeysCancelActiveWork() async {
        let f = DictationFixture()
        f.controller.setEnabled(true)
        await f.waitFor(.idle)
        f.keys.cancellationFails = true
        f.controller.receive(.pressed)
        XCTAssertEqual(f.controller.presentation, .error(.shortcut))
        XCTAssertTrue(f.recorder.captures.isEmpty)
        f.keys.cancellationFails = false
        f.clock.advance(to: 2)
        f.controller.receive(.pressed)
        f.controller.receive(.unavailable)
        XCTAssertEqual(f.controller.presentation, .error(.shortcut))
        XCTAssertEqual(f.recorder.captures.map(\.cancelled), [true])
        f.controller.shutdown()
    }
    func testCancellationOnPolishPresentationStopsThePolishRequest() async {
        let f = DictationFixture()
        await f.enable()
        f.speech.session.result = .text("cancelled")
        let cancelled = DictationTestGate<Void>()
        f.controller.onChange = {
            if f.controller.presentation == .polishing {
                f.controller.onChange = nil
                f.controller.cancel()
                cancelled.resume(())
            }
        }
        f.hold()
        await cancelled.value()
        f.speech.session.result = .text("kept")
        f.hold()
        await f.waitFor(.pasted)
        XCTAssertEqual(f.polisher.requests.count, 1)
        XCTAssertEqual(f.controller.lastDictation?.heardText, "kept")
        f.controller.shutdown()
    }

    func testShortHoldCancelsAndExactThresholdDeliversSelectedText() async {
        let f = DictationFixture()
        await f.enable()
        f.hold(0.299)
        XCTAssertEqual(f.controller.presentation, .idle)
        XCTAssertTrue(f.recorder.captures[0].cancelled)
        XCTAssertNil(f.speech.session.audioSamples)
        f.clock.now = 0
        f.hold()
        XCTAssertTrue(f.recorder.captures[1].sealed)
        await f.waitFor(.pasted)
        XCTAssertEqual(f.paste.texts.map(\.value), ["polished"])
        XCTAssertEqual(f.controller.lastDictation?.heardText, "as heard")
        XCTAssertEqual(f.speech.session.audioSamples, [0.25])
        XCTAssertEqual(f.preparedHeard, ["as heard"])
        f.controller.shutdown()
    }

    func testDuplicateEventsAndHardLimitUseOneReleasePath() async {
        let f = DictationFixture()
        await f.enable()
        f.controller.receive(.pressed)
        f.controller.receive(.pressed)
        XCTAssertTrue(f.keys.cancellable)
        f.recorder.level?(0.6)
        f.clock.advance(to: 110)
        XCTAssertEqual(f.controller.presentation, .listening(level: 0.6, warning: true, microphone: nil))
        f.clock.advance(to: 120)
        f.controller.receive(.released)
        f.controller.receive(.pressed)
        f.clock.advance(to: 121)
        await f.waitFor(.pasted)
        XCTAssertEqual(f.recorder.captures.count, 1)
        XCTAssertEqual(f.paste.texts.map(\.value), ["polished"])
        XCTAssertFalse(f.keys.cancellable)
        f.controller.shutdown()
    }

    func testReleaseSealsPendingStartupAndCancelSuppressesItsResult() async {
        let f = DictationFixture()
        await f.enable()
        let gate = DictationTestGate<DictationAudio>()
        f.recorder.next.gate = gate
        f.hold()
        XCTAssertTrue(f.recorder.captures[0].sealed)
        await gate.waitUntilEntered()
        f.controller.receive(.cancelled)
        XCTAssertTrue(f.recorder.captures[0].cancelled)
        XCTAssertEqual(f.controller.presentation, .idle)
        gate.resume(.init(samples: [1], evidence: .init(voicedSeconds: 1, peak: 1)))
        f.hold()
        await f.waitFor(.pasted)
        XCTAssertEqual(f.paste.texts.map(\.value), ["polished"])
        f.controller.shutdown()
    }

    func testCancelledHoldIgnoresOldLevelAndTimerCallbacks() async {
        let f = DictationFixture()
        await f.enable()
        f.controller.receive(.pressed)
        let oldLevel = f.recorder.level
        let oldCallbacks = f.clock.callbacks.map(\.work)
        f.controller.receive(.cancelled)
        f.controller.receive(.released)
        f.controller.receive(.pressed)
        oldLevel?(1)
        oldCallbacks.forEach { $0() }
        XCTAssertEqual(f.controller.presentation, .listening(level: 0, warning: false, microphone: nil))
        XCTAssertEqual(f.paste.texts, [])
        f.controller.shutdown()
    }

    func testNoSpeechNamesTheMicrophoneUntilItExpiresAndSkipsContextPolishAndPaste() async {
        let f = DictationFixture()
        f.speech.session.result = .noSpeech
        f.recorder.next.microphone = TestMicrophones.desk
        await f.enable()
        f.controller.receive(.pressed)
        XCTAssertEqual(f.controller.presentation, .listening(level: 0, warning: false, microphone: "Desk Mic"))
        f.clock.now += 0.3
        f.release()
        await f.waitFor(.noSpeech(microphone: "Desk Mic"))
        XCTAssertEqual(f.preparedHeard, [])
        XCTAssertTrue(f.polisher.requests.isEmpty)
        XCTAssertTrue(f.paste.texts.isEmpty)
        XCTAssertNil(f.controller.lastDictation)
        f.clock.advance(to: f.clock.now + 2)
        XCTAssertEqual(f.controller.presentation, .idle)
        f.controller.shutdown()
    }

    func testARejectedAPIKeyPastesTheLocalTextWithItsOwnNotice() async {
        let f = DictationFixture()
        f.polisher.result = .unavailable(.keyRejected(.google))
        await f.enable()
        f.hold()
        await f.waitFor(.keyRejected(.google))
        XCTAssertEqual(f.paste.texts.map(\.value), ["local"])
        f.clock.advance(to: f.clock.now + 2)
        XCTAssertEqual(f.controller.presentation, .idle)
        f.controller.shutdown()
    }

    func testUnavailablePolishUsesFallbackAndExpiryCannotEndNewHold() async {
        let f = DictationFixture()
        f.polisher.result = .unavailable(.notReady)
        await f.enable()
        f.hold()
        await f.waitFor(.unpolished)
        XCTAssertEqual(f.paste.texts.map(\.value), ["local"])
        let expiry = f.clock.callbacks.last!.work
        f.controller.receive(.pressed)
        expiry()
        XCTAssertEqual(f.controller.presentation, .listening(level: 0, warning: false, microphone: nil))
        f.controller.cancel()
        f.hold()
        await f.waitFor(.unpolished)
        f.clock.advance(to: f.clock.now + 2)
        XCTAssertEqual(f.controller.presentation, .idle)
        f.controller.shutdown()
    }

    func testCancelAndDisableAtSpeechAndPolishBoundariesPreventDelivery() async {
        for disable in [false, true] {
            for atPolish in [false, true] {
                let f = DictationFixture()
                let speechGate = DictationTestGate<DictationSpeechResult>()
                let polishGate = DictationTestGate<DictationPolishResult>()
                if atPolish { f.polisher.gate = polishGate } else { f.speech.session.gate = speechGate }
                await f.enable()
                f.hold()
                if atPolish { await polishGate.waitUntilEntered() } else { await speechGate.waitUntilEntered() }
                if disable { f.controller.setEnabled(false) } else { f.controller.cancel() }
                if atPolish { polishGate.resume(.polished(PasteText("stale")!)) }
                else { speechGate.resume(.text("stale")) }
                f.speech.session.gate = nil
                f.polisher.gate = nil
                if disable { await f.enable() }
                f.hold()
                await f.waitFor(.pasted)
                XCTAssertEqual(f.paste.texts.map(\.value), ["polished"])
                XCTAssertEqual(f.controller.lastDictation?.heardText, "as heard")
                f.controller.shutdown()
            }
        }
    }

    func testAFocusChangeDuringTranscriptionOrPolishPastesNothingAndKeepsTheWordsForReplay() async {
        for atPolish in [false, true] {
            let f = DictationFixture()
            let speechGate = DictationTestGate<DictationSpeechResult>()
            let polishGate = DictationTestGate<DictationPolishResult>()
            if atPolish { f.polisher.gate = polishGate } else { f.speech.session.gate = speechGate }
            await f.enable()
            f.hold()
            if atPolish { await polishGate.waitUntilEntered() } else { await speechGate.waitUntilEntered() }
            f.targeting.app = .init(pid: 2, name: "Chat")
            if atPolish { polishGate.resume(.polished(PasteText("polished")!)) } else { speechGate.resume(.text("as heard")) }
            await f.waitUntilDone()
            XCTAssertEqual(f.controller.presentation, .notPasted(.focusChanged, inHistory: true))
            XCTAssertEqual(f.kept.map(\.value), ["polished"])
            XCTAssertTrue(f.paste.texts.isEmpty)
            XCTAssertEqual(f.polisher.requests.map(\.appName), ["Editor"])
            XCTAssertEqual(f.targeting.targetReads, [1])
            XCTAssertEqual(f.targeting.fieldReads, [])
            XCTAssertEqual(f.controller.lastDictation, LastDictation(heardText: "as heard", selectedText: PasteText("polished")!))
            let shownAt = f.clock.now
            f.clock.advance(to: shownAt + 3.9)
            XCTAssertEqual(f.controller.presentation, .notPasted(.focusChanged, inHistory: true))
            f.clock.advance(to: shownAt + 4)
            XCTAssertEqual(f.controller.presentation, .idle)
            f.controller.pasteLastAgain()
            await f.waitUntilDone()
            XCTAssertEqual(f.controller.presentation, .pasted)
            XCTAssertEqual(f.paste.texts.map(\.value), ["polished"])
            XCTAssertEqual(f.kept.count, 1, "a pasted text is not kept")
            f.controller.shutdown()
        }
    }

    func testADictationCancelledDuringTheFieldCheckIsNotKept() async {
        let f = DictationFixture()
        let gate = DictationTestGate<Void>()
        f.targeting.fieldGate = gate
        await f.enable()
        f.hold()
        await gate.waitUntilEntered()
        f.targeting.field = DictationTestTargeting.textField(2)
        f.controller.cancel()
        f.targeting.fieldGate = nil
        gate.resume(())
        // The next dictation ends after the cancelled one.
        f.hold()
        await f.waitFor(.pasted)
        XCTAssertTrue(f.kept.isEmpty)
        f.controller.shutdown()
    }

    func testAnotherFieldInTheSameAppStopsThePasteAndAFieldThatCannotBeReadLeavesTheAppCheck() async {
        let one = DictationTestTargeting.textField(1), two = DictationTestTargeting.textField(2)
        // The field at release, the field before the paste, and whether the paste goes ahead.
        let cases: [(DictationField?, DictationField?, Bool)] = [(one, one, true), (one, two, false),
                                                                (nil, two, true), (one, nil, true)]
        for (released, current, pastes) in cases {
            let f = DictationFixture()
            let polishGate = DictationTestGate<DictationPolishResult>()
            f.polisher.gate = polishGate
            f.targeting.field = released
            await f.enable()
            f.hold()
            await polishGate.waitUntilEntered()
            f.targeting.field = current
            polishGate.resume(.polished(PasteText("polished")!))
            await f.waitUntilDone()
            XCTAssertEqual(f.controller.presentation, pastes ? .pasted : .notPasted(.focusChanged, inHistory: true))
            XCTAssertEqual(f.paste.texts.count, pastes ? 1 : 0)
            XCTAssertEqual(f.targeting.fieldReads, released == nil ? [] : [1])
            f.controller.shutdown()
        }
    }

    func testCancelAndDisableDuringContextPreparationKeepPreviousWords() async {
        for disable in [false, true] {
            let f = DictationFixture()
            await f.enable()
            f.hold()
            await f.waitFor(.pasted)
            let last = f.controller.lastDictation
            let gate = DictationTestGate<Void>()
            f.textGate = gate
            f.speech.session.result = .text("cancelled words")
            f.hold()
            await gate.waitUntilEntered()
            f.controller.receive(.pressed)
            XCTAssertEqual(f.recorder.captures.count, 2)
            if disable { f.controller.setEnabled(false) } else { f.controller.cancel() }
            XCTAssertEqual(f.controller.lastDictation, last)
            gate.resume(())
            f.textGate = nil
            if disable { await f.enable() }
            f.speech.session.result = .noSpeech
            f.hold()
            await f.waitFor(.noSpeech(microphone: nil))
            XCTAssertEqual(f.controller.lastDictation, last)
            XCTAssertEqual(f.paste.texts.map(\.value), ["polished"])
            f.controller.shutdown()
        }
    }

    func testOldKeyCallbackCannotStartCaptureInNewEnable() async {
        let f = DictationFixture()
        await f.enable()
        let oldKeys = f.keys.receive
        f.controller.setEnabled(false)
        await f.enable()
        oldKeys?(.pressed)
        XCTAssertEqual(f.controller.presentation, .idle)
        XCTAssertTrue(f.recorder.captures.isEmpty)
        f.keys.receive?(.pressed)
        XCTAssertEqual(f.controller.presentation, .listening(level: 0, warning: false, microphone: nil))
        XCTAssertEqual(f.recorder.captures.count, 1)
        f.controller.shutdown()
        XCTAssertTrue(f.recorder.captures[0].cancelled)
    }

    func testLatePreparationReleasesOnlyItsOwnResource() async {
        let f = DictationFixture()
        let gate = DictationTestGate<any DictationSpeechSession>()
        f.speech.gate = gate
        f.controller.setEnabled(true)
        await gate.waitUntilEntered()
        f.controller.setEnabled(false)
        XCTAssertNil(f.keys.receive)
        f.speech.gate = nil
        await f.enable()
        let stale = DictationTestSession()
        gate.resume(stale)
        f.hold()
        await f.waitFor(.pasted)
        XCTAssertTrue(stale.released)
        XCTAssertFalse(f.speech.session.released)
        XCTAssertEqual(f.paste.texts.map(\.value), ["polished"])
        f.controller.shutdown()
        XCTAssertTrue(f.speech.session.released)
    }

    func testAKeyHeldWhileTheModelLoadsShowsWhyUntilReleaseAndRecordsNothing() async {
        let f = DictationFixture()
        let gate = DictationTestGate<any DictationSpeechSession>()
        f.speech.gate = gate
        f.controller.setEnabled(true)
        await gate.waitUntilEntered()
        XCTAssertEqual(f.controller.presentation, .loading)
        f.keys.receive?(.pressed)
        XCTAssertEqual(f.controller.presentation, .preparingModel)
        f.speech.downloading?(true)
        XCTAssertEqual(f.controller.presentation, .downloadingModel)
        f.keys.receive?(.released)
        XCTAssertEqual(f.controller.presentation, .loading)
        f.keys.receive?(.pressed)
        f.keys.receive?(.cancelled)
        XCTAssertEqual(f.controller.presentation, .loading)
        f.keys.receive?(.pressed)
        f.speech.downloading?(false)
        XCTAssertEqual(f.controller.presentation, .preparingModel)
        gate.resume(f.speech.session)
        await f.waitFor(.idle)
        f.keys.receive?(.released)
        XCTAssertTrue(f.recorder.captures.isEmpty)
        f.controller.shutdown()
    }

    func testPolishReadinessDoesNotBlockLocalFallback() async {
        let f = DictationFixture()
        let gate = DictationTestGate<Void>()
        f.polisher.preparationGate = gate
        f.polisher.result = .unavailable(.notReady)
        await f.enable()
        await gate.waitUntilEntered()
        f.hold()
        await f.waitFor(.unpolished)
        XCTAssertEqual(f.paste.texts.map(\.value), ["local"])
        f.controller.shutdown()
        gate.resume(())
    }

    func testPasteFailureRetainsWordsForReplayAcrossDisable() async {
        let f = DictationFixture()
        f.paste.failure = DictationTestError.failed
        await f.enable()
        f.hold()
        await f.waitUntilDone()
        XCTAssertEqual(f.controller.lastDictation, LastDictation(heardText: "as heard", selectedText: PasteText("polished")!))
        f.controller.setEnabled(false)
        XCTAssertNotNil(f.controller.lastDictation)
        await f.enable()
        f.paste.failure = nil
        f.controller.pasteLastAgain()
        await f.waitFor(.pasted)
        XCTAssertEqual(f.paste.texts.map(\.value), ["polished", "polished"])
        XCTAssertEqual(f.preparedHeard, ["as heard"])
        f.controller.shutdown()
    }

    func testCancelledPasteCleanupBlocksReplayAndNewHoldAcrossEnable() async {
        let f = DictationFixture()
        let gate = DictationTestGate<Void>()
        f.paste.gate = gate
        await f.enable()
        f.hold()
        await gate.waitUntilEntered()
        f.controller.cancel()
        XCTAssertEqual(f.controller.presentation, .idle)
        f.controller.pasteLastAgain()
        f.controller.receive(.pressed)
        XCTAssertEqual(f.recorder.captures.count, 1)
        f.controller.setEnabled(false)
        await f.enable()
        f.controller.pasteLastAgain()
        f.controller.receive(.pressed)
        XCTAssertEqual(f.recorder.captures.count, 1)
        XCTAssertEqual(f.paste.texts.count, 1)
        f.paste.gate = nil
        f.paste.failure = DictationTestError.failed
        gate.resume(())
        await f.paste.whenIdle()
        f.paste.failure = nil
        f.controller.pasteLastAgain()
        await f.waitFor(.pasted)
        XCTAssertTrue(f.kept.isEmpty, "a cancelled dictation is not kept")
        XCTAssertEqual(f.paste.texts.map(\.value), ["polished", "polished"])
        f.controller.shutdown()
    }

    func testKeyRegistrationFailureKeepsModelAndRetriesWithoutReload() async {
        let f = DictationFixture()
        f.keys.fails = true
        f.controller.setEnabled(true)
        await f.waitFor(.error(.shortcut))
        f.controller.receive(.pressed)
        XCTAssertTrue(f.recorder.captures.isEmpty)
        f.clock.advance(to: 2)
        XCTAssertEqual(f.controller.presentation, .idle)
        XCTAssertFalse(f.speech.session.released)
        f.keys.fails = false
        f.controller.setAccess(true)
        f.keys.receive?(.pressed)
        XCTAssertEqual(f.controller.presentation, .listening(level: 0, warning: false, microphone: nil))
        f.controller.shutdown()
    }

    func testTheRecordingGoesOnForAMomentAfterReleaseAndACancelInThatTimeDiscardsIt() async {
        let f = DictationFixture()
        await f.enable()
        f.controller.receive(.pressed)
        f.clock.advance(to: 1)
        f.controller.receive(.released)
        XCTAssertEqual(f.controller.presentation, .transcribing)
        f.clock.advance(to: 1.14)
        XCTAssertFalse(f.recorder.captures[0].sealed)
        f.clock.advance(to: 1.15)
        XCTAssertTrue(f.recorder.captures[0].sealed)
        await f.waitFor(.pasted)

        f.controller.receive(.pressed)
        f.clock.advance(to: 5)
        f.controller.receive(.released)
        f.controller.receive(.cancelled)
        f.clock.advance(to: 6)
        XCTAssertEqual(f.controller.presentation, .idle)
        XCTAssertFalse(f.recorder.captures[1].sealed)
        XCTAssertTrue(f.recorder.captures[1].cancelled)
        f.controller.shutdown()
    }

    func testThePillWaitsForTheFirstSoundOfTheMicrophone() async {
        let f = DictationFixture()
        f.recorder.startsAtOnce = false
        await f.enable()
        f.controller.receive(.pressed)
        XCTAssertEqual(f.controller.presentation, .startingMicrophone)
        f.recorder.started?()
        XCTAssertEqual(f.controller.presentation, .listening(level: 0, warning: false, microphone: nil))
        f.controller.shutdown()
    }

    func testAPressDuringWorkOrARestoreShowsStillWorkingForAMomentAndRecordsNothing() async {
        let f = DictationFixture()
        let speechGate = DictationTestGate<DictationSpeechResult>()
        let pasteGate = DictationTestGate<Void>()
        f.speech.session.gate = speechGate
        f.paste.gate = pasteGate
        await f.enable()
        f.hold()
        await speechGate.waitUntilEntered()
        f.controller.receive(.pressed)
        XCTAssertEqual(f.controller.presentation, .stillWorking)
        f.clock.advance(to: f.clock.now + 1.5)
        XCTAssertEqual(f.controller.presentation, .transcribing)

        speechGate.resume(.text("as heard"))
        await pasteGate.waitUntilEntered()
        f.controller.cancel()
        XCTAssertEqual(f.controller.presentation, .idle)
        f.controller.receive(.pressed)
        XCTAssertEqual(f.controller.presentation, .stillWorking)
        f.clock.advance(to: f.clock.now + 1.5)
        XCTAssertEqual(f.controller.presentation, .idle)
        XCTAssertEqual(f.recorder.captures.count, 1)
        pasteGate.resume(())
        await f.paste.whenIdle()
        f.controller.shutdown()
    }

    func testAFailedModelLoadTriesAgainAtTheNextHoldAndARefreshDoesNotRepeatIt() async {
        let f = DictationFixture()
        f.speech.fails = true
        f.controller.setEnabled(true)
        await f.waitFor(.error(.speechModel))
        f.controller.setEnabled(true)
        f.clock.advance(to: 4)
        XCTAssertEqual(f.controller.presentation, .disabled)
        f.controller.setEnabled(true)
        XCTAssertEqual(f.speech.loads, 1)

        f.speech.fails = false
        f.keys.receive?(.pressed)
        XCTAssertEqual(f.controller.presentation, .preparingModel)
        await f.waitFor(.idle)
        f.keys.receive?(.released)
        XCTAssertEqual(f.speech.loads, 2)
        XCTAssertTrue(f.recorder.captures.isEmpty)
        f.hold()
        await f.waitFor(.pasted)
        f.controller.shutdown()
    }

    func testARefreshRepeatsAFailedDownload() async {
        let f = DictationFixture()
        f.speech.fails = true
        f.speech.failsWhileDownloading = true
        f.controller.setEnabled(true)
        await f.waitFor(.error(.speechModel))
        f.clock.advance(to: 4)
        f.speech.fails = false
        await f.enable()
        XCTAssertEqual(f.speech.loads, 2)
        f.controller.shutdown()
    }

    func testDisableAfterAFailedModelLoadStopsTheKeys() async {
        let f = DictationFixture()
        f.speech.fails = true
        f.controller.setEnabled(true)
        await f.waitFor(.error(.speechModel))
        XCTAssertNotNil(f.keys.receive)
        f.controller.setEnabled(false)
        XCTAssertNil(f.keys.receive)
        XCTAssertEqual(f.controller.presentation, .disabled)
    }

    func testALostShortcutShowsWhyAndKeepsTheInputForItsReturn() async {
        let f = DictationFixture()
        await f.enable()
        f.keys.receive?(.paused)
        XCTAssertEqual(f.controller.presentation, .error(.shortcut))
        f.clock.advance(to: 2)
        f.keys.receive?(.resumed)
        f.keys.receive?(.pressed)
        XCTAssertEqual(f.controller.presentation, .listening(level: 0, warning: false, microphone: nil))
        f.controller.shutdown()
    }

    func testAPasteThatFailsKeepsTheTextAndTellsTheReasonAndThePlace() async {
        let cases: [(any Error, DictationPasteBlock, Bool)] = [
            (DictationPasteError.snapshot, .clipboardUnreadable, true),
            (CGEventKeystrokeSender.Failure.notAllowed, .accessibilityOff, true),
            (DictationPasteError.changed, .failed, true),
            (DictationPasteError.changed, .failed, false),
        ]
        for (error, block, inHistory) in cases {
            let f = DictationFixture()
            f.paste.failure = error
            f.historyTakesText = inHistory
            await f.enable()
            f.hold()
            await f.waitUntilDone()
            XCTAssertEqual(f.controller.presentation, .notPasted(block, inHistory: inHistory))
            XCTAssertEqual(f.kept.map(\.value), ["polished"])

            f.controller.pasteLastAgain()
            await f.waitUntilDone()
            XCTAssertEqual(f.controller.presentation, .notPasted(block, inHistory: inHistory))
            XCTAssertEqual(f.kept.map(\.value), ["polished", "polished"])
            let shownAt = f.clock.now
            f.clock.advance(to: shownAt + 3.9)
            XCTAssertEqual(f.controller.presentation, .notPasted(block, inHistory: inHistory))
            f.clock.advance(to: shownAt + 4)
            XCTAssertEqual(f.controller.presentation, .idle)
            f.controller.shutdown()
        }
    }

    func testAPastedTextWithALostClipboardIsNotKept() async {
        let f = DictationFixture()
        f.paste.failure = DictationPasteError.restore
        await f.enable()
        f.hold()
        await f.waitUntilDone()
        XCTAssertEqual(f.controller.presentation, .error(.clipboardNotRestored))
        XCTAssertTrue(f.controller.canPasteLast)
        XCTAssertTrue(f.kept.isEmpty)
        f.controller.shutdown()
    }

    func testNoSpeechOffersQuickSwitchOnlyWhenAnotherMicrophoneIsConnected() async {
        let f = DictationFixture()
        let jabra = MicrophoneDevice(uid: "jabra", name: "Jabra Headset")
        let builtIn = TestMicrophones.builtIn
        f.microphones.devices = MicrophoneDevices(all: [jabra], systemDefault: jabra)
        f.speech.session.result = .noSpeech
        await f.enable()

        f.recorder.next.microphone = jabra
        f.hold()
        await f.waitFor(.noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: false))
        f.clock.advance(to: f.clock.now + 2)
        XCTAssertEqual(f.controller.presentation, .idle)

        f.microphones.devices = MicrophoneDevices(all: [builtIn, jabra], systemDefault: jabra)
        f.recorder.next.microphone = jabra
        f.hold()
        await f.waitFor(.noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: true))
        f.clock.advance(to: f.clock.now + 2)
        XCTAssertEqual(f.controller.presentation, .noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: true))
        f.clock.advance(to: f.clock.now + 4)
        XCTAssertEqual(f.controller.presentation, .idle)
        f.controller.shutdown()
    }

    func testQuickSwitchPausesExpirySavesSelectionAndConfirms() async {
        let f = DictationFixture()
        let jabra = MicrophoneDevice(uid: "jabra", name: "Jabra Headset")
        let builtIn = TestMicrophones.builtIn
        f.microphones.devices = MicrophoneDevices(all: [builtIn, jabra], systemDefault: jabra)
        f.speech.session.result = .noSpeech
        await f.enable()

        f.recorder.next.microphone = jabra
        f.hold()
        await f.waitFor(.noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: true))

        f.controller.pauseNoticeExpiry()
        f.clock.advance(to: f.clock.now + 20)
        XCTAssertEqual(f.controller.presentation, .noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: true))

        f.controller.resumeNoticeExpiry()
        f.clock.advance(to: f.clock.now + 1)
        XCTAssertEqual(f.controller.presentation, .noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: true))
        f.clock.advance(to: f.clock.now + 1)
        XCTAssertEqual(f.controller.presentation, .idle)

        f.recorder.next.microphone = jabra
        f.hold()
        await f.waitFor(.noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: true))

        f.controller.pauseNoticeExpiry()
        f.controller.switchMicrophone(to: builtIn)
        f.controller.resumeNoticeExpiry()
        XCTAssertEqual(f.selectedMicrophones, [builtIn])
        XCTAssertEqual(f.controller.presentation, .microphoneSwitched("MacBook Pro Microphone"))
        f.clock.advance(to: f.clock.now + 2)
        XCTAssertEqual(f.controller.presentation, .idle)

        f.microphones.devices = MicrophoneDevices(all: [builtIn, jabra], systemDefault: builtIn)
        f.controller.switchMicrophone(to: nil)
        XCTAssertEqual(f.selectedMicrophones, [builtIn, nil])
        XCTAssertEqual(f.controller.presentation, .microphoneSwitched("MacBook Pro Microphone"))
        f.clock.advance(to: f.clock.now + 2)
        XCTAssertEqual(f.controller.presentation, .idle)
        f.controller.shutdown()
    }

    func testAMicrophoneChoiceDuringANewDictationSavesTheChoiceAndLeavesTheDictationRunning() async {
        let f = DictationFixture()
        let jabra = MicrophoneDevice(uid: "jabra", name: "Jabra Headset")
        let builtIn = TestMicrophones.builtIn
        f.microphones.devices = MicrophoneDevices(all: [builtIn, jabra], systemDefault: jabra)
        f.speech.session.result = .noSpeech
        await f.enable()
        f.recorder.next.microphone = jabra
        f.hold()
        await f.waitFor(.noSpeech(microphone: "Jabra Headset", canSwitchMicrophone: true))
        f.controller.pauseNoticeExpiry()

        // The key goes down while the microphone menu of the notice is still open.
        f.keys.receive?(.pressed)
        let listening = f.controller.presentation
        f.controller.switchMicrophone(to: builtIn)

        XCTAssertEqual(f.selectedMicrophones, [builtIn])
        XCTAssertEqual(f.controller.presentation, listening)
        XCTAssertFalse(f.recorder.captures[1].cancelled)
        f.controller.shutdown()
    }

    func testEscapeCancellationEndsWhenPasteBeginsAndStaysOffDuringPasteLastAgain() async {
        let f = DictationFixture()
        let polishGate = DictationTestGate<DictationPolishResult>()
        let pasteGate = DictationTestGate<Void>()
        f.polisher.gate = polishGate
        f.paste.gate = pasteGate
        await f.enable()
        XCTAssertFalse(f.keys.cancellable)

        f.controller.receive(.pressed)
        XCTAssertTrue(f.keys.cancellable)
        f.clock.now += 0.3
        f.release()
        await polishGate.waitUntilEntered()
        XCTAssertTrue(f.keys.cancellable)

        polishGate.resume(.polished(PasteText("polished")!))
        await pasteGate.waitUntilEntered()
        XCTAssertFalse(f.keys.cancellable, "Escape interception must stop once paste starts")

        pasteGate.resume(())
        await f.waitFor(.pasted)
        XCTAssertFalse(f.keys.cancellable)

        let replayGate = DictationTestGate<Void>()
        f.paste.gate = replayGate
        f.controller.pasteLastAgain()
        XCTAssertFalse(f.keys.cancellable, "Replay must not register Escape cancellation")
        await replayGate.waitUntilEntered()
        XCTAssertFalse(f.keys.cancellable)
        replayGate.resume(())
        await f.waitFor(.pasted)
        XCTAssertEqual(f.paste.texts.map(\.value), ["polished", "polished"])
        f.controller.shutdown()
    }
}
