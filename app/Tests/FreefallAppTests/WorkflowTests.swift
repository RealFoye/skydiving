import Foundation
import Testing
import FreefallCore
@testable import FreefallApp

@Suite struct WorkflowTests {
    @Test func olderStepsLoadAndFailuresRetainOnlyKnownCodes() throws {
        let old = #"{"id":"c1","line":"move 12 30","text":"Action failed","status":"failed","ok":false,"via":"none"}"#
        var step = try JSONDecoder().decode(Step.self, from: Data(old.utf8))
        let record = TaskRecord(id: "t1", title: "test", state: "stopped", started: Date(), mode: "drive")
        #expect(step.failureCode == nil)
        #expect(Step.safeFailureCode("unknown: private window text") == nil)
        #expect(Step.safeFailureCode("stale_target_extra") == nil)
        step.failureCode = Step.safeFailureCode("stale_target: private window text")
        let encoded = try JSONEncoder().encode(step)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private"))
        #expect(try JSONDecoder().decode(Step.self, from: encoded).failureCode == "stale_target")
        Lang.$override.withValue(.chinese) {
            #expect(record.caption(for: step).contains("目标已变化"))
        }
        Lang.$override.withValue(.english) {
            #expect(record.caption(for: step).contains("target changed"))
        }
    }

    @MainActor @Test func channelAndFullRequestsReachTheRightRoute() {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        let qq = "用 QQ 给研发群发消息说明天见"
        s.ask(qq)
        #expect(s.deliveryRequested && !s.localBusy)
        #expect(s.chatDraft == ChatDraft(kind: .group, recipient: "研发群", body: "明天见", channel: .qq))
        #expect(FloatingBar(state: s).title.contains("QQ"))
        #expect(!s.claimWrite(ticket: s.localTicket, review: s.reviewVersion, app: WeChatSearch.app))
        s.discardDraft()
        s.submitTranscript("在扣扣给小林发消息说明天见")
        #expect(s.chatDraft?.channel == .qq)
        #expect(s.chatDraft?.recipient == "小林")
        s.discardDraft()
        for task in ["用钉钉在研发群里发消息说开会", "在飞书里给研发群发消息说开会", "用企业微信给研发群发消息说开会",
                     "先查订单，再给研发群发消息", "先写一个 Word 文档，然后发给小林", "打开 Notion，接着输入清单",
                     "先算总价，同时拟标题，再把两者写进 Word"] {
            s.ask(task)
            #expect(!s.hasDraft && s.pendingText.last?.text == task, "\(task)")
        }
        #expect(!RequestRouting.compound("用微信给小林发消息说“先吃饭，然后看电影”"))
        #expect(RequestRouting.localChat("在 QQ 群里发消息")?.valid == false)
        #expect(s.routeDraft("用微信给小林起草一条消息说明天见"))
        #expect(s.chatDraft == ChatDraft(kind: .person, recipient: "小林", body: "明天见"))
        #expect(!s.deliveryRequested)
        #expect(s.routeDraft("用微信给小林发消息说明天见，不要发送"))
        #expect(s.chatDraft?.body == "明天见" && !s.deliveryRequested)
        #expect(s.phaseLabel("steps:0/4/2")?.contains("2") == true)
        #expect(s.phaseLabel("steps:0/4/9") == nil)
        #expect(s.phaseLabel("steps:0/4/body") == nil)
    }

    @MainActor @Test func directDeliveryReminderRequiresOptInAndAnExactRequest() throws {
        let s = onboardingState()
        s.mode = .background
        let direct = "用微信给小林发消息说明天见"
        #expect(s.routeDraft(direct))
        let chat = try #require(s.chatDraft)
        #expect(s.deliveryRequested && !s.matchesDirectDelivery(chat, input: direct))
        #expect(!s.setAutomaticActions(true))
        #expect(s.setAutomaticActions(true, acknowledged: true))
        // Only test the classifier. Delivery still requires a separate confirmation.
        #expect(s.matchesDirectDelivery(chat, input: direct))
        #expect(!s.matchesDirectDelivery(chat, input: "用微信给小林发消息说后天见"))
        s.captureMode = .app
        s.privateApp = "备忘录"
        #expect(!s.matchesDirectDelivery(chat, input: direct))
        s.privateApp = "QQ"
        let qq = "用 QQ 给小林发消息说明天见"
        #expect(s.routeDraft(qq))
        let target = try #require(s.chatDraft)
        #expect(s.matchesDirectDelivery(target, input: qq))
        let indirect = "用 QQ 给小林发消息告诉他我刚查到的结果"
        #expect(s.routeDraft(indirect))
        let proposal = try #require(s.chatDraft)
        #expect(!s.matchesDirectDelivery(proposal, input: indirect))
        #expect(s.routeDraft(qq))
        s.speechVocabulary = "联系人：小琳"
        s.refreshSuggestions()
        #expect(!s.matchesDirectDelivery(target, input: qq))
        for text in ["不要发送", "起草一条消息", "微信给小林发消息说开会，先别发", "给小林发消息吗？"] {
            #expect(!RequestRouting.wantsDelivery(text))
        }
        #expect(!RequestRouting.explicitChannel("给研发群发消息说开会", channel: .wechat))
        s.mode = .dryRun
        #expect(!s.matchesDirectDelivery(target, input: qq))
    }

    @MainActor @Test func explicitPenNeedsForegroundAndExplicitImageStillWorks() {
        let s = onboardingState()
        let task = "在备忘录里用画笔画一只小猪"
        s.mode = .background
        #expect(s.routeDraft(task))
        s.discardDraft()
        s.mode = .drive
        s.driveConsent = true
        #expect(!s.routeDraft(task))
        #expect(s.routeDraft("在备忘录里插入图片，画一只小猪"))
        #expect(s.documentDraft?.kind == .notesDrawing)
    }

    @Test func deliveryRequiresNewEvidenceAndPressesAtMostOnce() async throws {
        typealias View = VerifiedDelivery.Observation
        for scenario in ["new", "denied", "changed", "old", "lost", "switch", "notCleared"] {
            var presses = 0
            var polls = 0
            var view: View? = View(editor: "开会", outgoing: 3)
            do {
                try await VerifiedDelivery.submit("开会", read: { view }, authorize: {
                    if scenario == "changed" { view = View(editor: "改动", outgoing: 3) }
                    return scenario != "denied"
                }, press: {
                    presses += 1
                    return scenario != "lost"
                }, wait: {
                    polls += 1
                    if polls == 2 {
                        view = scenario == "switch" ? nil :
                            View(editor: scenario == "notCleared" ? "开会" : "", outgoing: scenario == "old" ? 3 : 4)
                    }
                })
                #expect(scenario == "new")
            } catch let error as VerifiedDelivery.Issue {
                #expect(scenario != "new")
                #expect((error == .notSubmitted) == ["changed", "denied"].contains(scenario))
            }
            #expect(presses == (["changed", "denied"].contains(scenario) ? 0 : 1))
        }
    }
    @MainActor @Test func compactDeliveryParsesButStillNeedsReview() throws {
        let s = onboardingState()
        s.mode = .drive
        s.driveConsent = true
        for phrase in ["打开微信给林小山发一个你好。", "打开微信，给林小山发个你好", "用QQ给林小山发一条明天见"] {
            #expect(s.routeDraft(phrase))
            let draft = try #require(s.chatDraft)
            #expect(draft.recipient == "林小山")
            #expect(draft.body == (phrase.contains("明天见") ? "明天见" : "你好"))
            #expect(s.deliveryRequested)
            #expect(s.setAutomaticActions(false))
            #expect(!s.matchesDirectDelivery(draft, input: phrase))
            #expect(s.setAutomaticActions(true, acknowledged: true))
            #expect(!s.matchesDirectDelivery(draft, input: phrase), "\(phrase)")
            s.discardDraft()
        }
        for phrase in ["打开微信给林小山发一个红包", "打开微信给林小山发一个表情包", "打开微信给林小山发一个你好，先别发",
                       "打开微信给林小山发一个刚刚汇总的结果", "打开微信给林小山发个截图", "打开微信给林小山发一个定位"] {
            if s.routeDraft(phrase), let draft = s.chatDraft {
                #expect(!s.matchesDirectDelivery(draft, input: phrase), "\(phrase)")
            }
            s.discardDraft()
        }
    }
}
