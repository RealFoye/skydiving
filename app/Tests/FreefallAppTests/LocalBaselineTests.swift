import AVFoundation
import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// The 37e choices are independent. A local upgrade must neither enable an
/// option on a new install nor turn it off for someone who opted in.
@Suite @MainActor struct LocalBaselineTests {
    @Test func preservesSavedChoicesAcrossLaunches() throws {
        _ = onboardingState() // select the test Keychain service
        let name = "dev.realfoye.skydiving.local-check." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let initial = isolatedAppState(store)
        #expect(!initial.fullAuthority && !initial.driveConsent && initial.confirmRisky && !initial.reviewSpeech)
        for full in [true, false] {
            for automatic in [true, false] {
                store.set(full, forKey: "fullAuthorityV1")
                store.set(automatic, forKey: "automaticActionsAcknowledgedV1")
                store.set(!automatic, forKey: "driveConsent")
                store.set(!full, forKey: "reviewSpeech")
                store.set(7, forKey: "countdown")
                let reloaded = isolatedAppState(store)
                #expect(reloaded.fullAuthority == full && reloaded.confirmRisky == !automatic)
                #expect(reloaded.driveConsent == !automatic && reloaded.reviewSpeech == !full)
                #expect(reloaded.countdown == 7)
            }
        }
        // swift test can exit successfully after running zero Swift Testing
        // cases. The local build wrapper looks for this non-localized marker.
        print("SKYDIVING_LOCAL_BASELINE_RAN")
    }

    @Test func aPendingQuestionPausesOnlyItsOwnTask() {
        let s = onboardingState()
        s.status = .connecting
        s.mode = .background
        s.tasks = []
        s.micPermission = { .denied }
        s.startMicrophone = { Issue.record("Unexpected microphone request") }
        var writes = 0, reminders = 0
        s.documentRunner = { _ in writes += 1 }
        let question = TaskQuestion(taskID: "1", questionID: String(repeating: "a", count: 32),
                                    prompt: "Which tab?", timeout: 120)
        s.updateQuestion(question)
        s.questionChanged = { reminders += 1 }
        let doc = "新建一个 Word 文档，输入明天上午九点开会"
        s.startListening()
        s.ask(doc)
        #expect(s.question == question && reminders == 2)
        #expect(!s.listening && s.pendingText.isEmpty && !s.hasDraft && writes == 0)
        s.updateQuestion(nil)
        s.ask(doc)
        #expect(writes == 1 && s.pendingText.isEmpty && s.searchBoard == nil)
    }
}
