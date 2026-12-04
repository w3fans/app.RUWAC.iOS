import Testing
@testable import RUWAC

struct PaneDictationTests {
    @MainActor @Test func lateStartupCompletionCannotStopTheReplacementDictation() {
        let attempt = PaneDictationAttempt()
        let previous = attempt.begin()
        attempt.invalidate()
        let replacement = attempt.begin()
        var stops = 0
        func suspend() {
            stops += 1
            attempt.invalidate()
        }

        #expect(!attempt.canContinue(previous, cancelled: false, onCancel: suspend))
        #expect(!attempt.canContinue(previous, cancelled: true, onCancel: suspend))
        #expect(stops == 0)
        #expect(attempt.owns(replacement))
        #expect(attempt.canContinue(replacement, cancelled: false, onCancel: suspend))

        #expect(!attempt.canContinue(replacement, cancelled: true, onCancel: suspend))
        #expect(!attempt.owns(replacement))
        #expect(stops == 1)
    }

    @MainActor @Test func reconnectPreservesEachForegroundCommandsUnacceptedTranscript() {
        let drafts = PaneTranscripts()
        let host = SavedHost(name: "Host", hostname: "node", username: "test")
        func job(_ command: String) -> TerminalJob {
            TerminalJob(session: "s", window: "w", pane: "p", pid: 40, started: 1,
                        phase: "running", ended: false, foreground: .init(pid: 41, command: command))
        }
        let first = job("agent-é")
        let second = job("agent-e\u{301}")
        #expect(drafts.restoredTranscript(host: host, previous: nil, current: first, pending: "") == "")
        #expect(drafts.restoredTranscript(host: host, previous: first, current: first, pending: "live") == nil)
        #expect(drafts.restoredTranscript(host: host, previous: first, current: second, pending: "first") == "")
        #expect(drafts.restoredTranscript(host: host, previous: second, current: first, pending: "second") == "first")
        #expect(drafts.restoredTranscript(host: host, previous: first, current: second, pending: "") == "second")
        #expect(drafts.transcript(host: host, job: first).isEmpty)
    }

    @MainActor @Test func restoringTranscriptRequiresTheSameBookmarkRouteAndPaneProcess() {
        let drafts = PaneTranscripts()
        let host = SavedHost(name: "Host", hostname: "node", username: "test", socket: "/tmp/é")
        func job(_ started: UInt64, pane: String = "pane", foregroundPID: Int = 43, command: String = "agent-é",
                 folder: String? = "/tmp/é") -> TerminalJob {
            TerminalJob(session: "session", window: "window", pane: pane, pid: 42, started: started,
                        phase: "running", ended: false, foreground: .init(pid: foregroundPID, command: command, cwd: folder))
        }
        let original = job(1)
        drafts.save("review me", host: host, job: original)
        #expect(drafts.transcript(host: host, job: original) == "review me")
        #expect(drafts.transcript(host: host, job: job(2)).isEmpty)
        #expect(drafts.transcript(host: host, job: job(1, pane: "other")).isEmpty)
        #expect(drafts.transcript(host: host, job: job(1, foregroundPID: 44)).isEmpty)
        #expect(drafts.transcript(host: host, job: job(1, folder: "/tmp/e\u{301}")).isEmpty)
        #expect(drafts.transcript(host: host, job: job(1, command: "agent-e\u{301}")).isEmpty)
        #expect(PaneTranscripts().transcript(host: host, job: original).isEmpty)
        var changed = host
        changed.socket = "/tmp/e\u{301}"
        #expect(drafts.transcript(host: changed, job: original).isEmpty)
        changed = host
        changed.fingerprint = "different"
        #expect(drafts.transcript(host: changed, job: original).isEmpty)
        drafts.save("", host: host, job: original)
        #expect(drafts.transcript(host: host, job: original).isEmpty)
    }

    @MainActor @Test func addingDictationRequiresTheOriginalLiveForeground() throws {
        func job(command: String = "agent-é", pid: Int = 41, started: UInt64 = 2,
                 phase: String = "running") -> TerminalJob {
            TerminalJob(session: "s", window: "w", pane: "p", pid: 40, started: started,
                        phase: phase, ended: false, foreground: .init(pid: pid, command: command))
        }
        let original = job()
        try original.verifyInputTarget(job())
        for replacement in [job(command: "agent-e\u{301}"), job(pid: 42), job(started: 3), job(phase: "exited")] {
            #expect(throws: TerminalInputError.targetChanged) {
                try original.verifyInputTarget(replacement)
            }
        }
    }

    @Test func continuousFallbackReplacesPartialsAndIgnoresCallbacksFromEarlierPhrases() {
        var phrases = PaneSpeechPhrases()
        let first = phrases.begin()
        #expect(phrases.update("first", final: false, for: first) == "first")
        #expect(phrases.update("first phrase", final: true, for: first) == "first phrase")
        let second = phrases.begin()
        #expect(phrases.update("late old result", final: true, for: first) == nil)
        #expect(phrases.update(" ", final: false, for: second) == nil)
        #expect(phrases.update("second", final: false, for: second) == "first phrase second")
        #expect(phrases.update(" second phrase ", final: true, for: second) == "first phrase second phrase")
        let third = phrases.begin()
        #expect(phrases.update("last", final: true, for: third) == "first phrase second phrase last")
    }

    @Test func transcriptStagesEditableWordsAndPreservesTypedBytes() throws {
        let typed = "e\u{301}\t"
        let staged = try PaneSpeechText.append(" hello\n\u{1B}world ", to: typed)
        #expect(Array(staged.utf8) == Array((typed + "hello world").utf8))
        #expect(try PaneSpeechText.append(" ", to: typed) == typed)
        #expect(try PaneSpeechText.append("go", to: "please") == "please go")
        #expect(throws: TerminalInputError.invalidDraft) {
            try PaneSpeechText.append("界", to: String(repeating: "a", count: 32_766))
        }
    }
}
