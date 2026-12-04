import Testing
@testable import RUWAC

struct TerminalOutputTests {
    @Test func pickerRequiresRecentOptionsAndAnUnambiguousHighlight() {
        let options = "❯ 1. First\n  2. Second"
        #expect(TerminalPickerChoices.choices(options, provider: .claude).map(\.title) == ["First", "Second"])
        let transcript = options + "\n" + String(repeating: "Conversation resumed\n", count: 6)
        #expect(TerminalPickerChoices.choices(transcript, provider: .claude).isEmpty)
        #expect(TerminalPickerChoices.choices(options + "\n❯ 3. Third", provider: .claude).isEmpty)
        #expect(TerminalPickerChoices.choices(options + "\n  1. Later output", provider: .claude).isEmpty)
    }

    @Test func denseCodexPickerTakesPrecedenceOverAnEarlierNumberedPrompt() {
        let text = """
        ❯ 1. Earlier
          2. Another
        Resume a previous session
        Search threads
        › 5m ago  Add terminal picker
          now  Fix the build
        """
        let choices = TerminalPickerChoices.choices(text, provider: .codex)
        #expect(choices.map(\.title) == ["Add terminal picker", "Fix the build"])
        #expect(choices.map(\.highlighted) == [true, false])
    }

    @Test func readAloudChunksTheFullVisibleSnapshotWithoutBreakingGraphemes() {
        let output = TerminalOutput(" A\u{1b}[8msecret\u{1b}[28mB\u{1b}]0;title\u{7}\n", format: .ansi)
        #expect(output.speechExcerpt == "AB")
        let excerpt = "Start " + String(repeating: "界", count: 3_499) + "👩‍💻 End"
        let snapshot = TerminalOutput(excerpt + "\n", format: .ansi).speechExcerpt
        let chunks = TerminalOutput.speechChunks(snapshot)
        #expect(chunks.joined() == excerpt)
        #expect(chunks.first == "Start ")
        #expect(chunks[1].last == "👩‍💻")
        #expect(chunks.allSatisfy { $0.count <= 3_500 })
        #expect(TerminalOutput(" \n", format: .plain).speechExcerpt.isEmpty)
    }

    @Test func concealedRunsStayMaskedInSelectableTextAndAccessibility() {
        let output = TerminalOutput("A\u{1b}[8m界👩‍💻\t\nB\u{1b}[28mC", format: .ansi)
        #expect(output.plainText == "A  \t\n C")
        #expect(output.runs.map(\.displayText).joined() == output.plainText)
        #expect(output.speechExcerpt == "A\t\nC")
    }

    @Test func plainAndLegacySnapshotsRespectEmbeddedConcealAndReset() {
        for format: CaptureFormat? in [.plain, nil] {
            let input = "A\u{1b}[38;5;8mB\u{1b}[31;8mhidden\nline\u{1b}[28mC\u{1b}[8mX\u{1b}[mD"
            let output = TerminalOutput(input, format: format)
            #expect(output.speechExcerpt == "AB\nCD")
            #expect(output.plainText == "AB      \n    C D")
            #expect(output.runs.allSatisfy { $0.style.foreground == nil })
        }
    }

    @Test func rendersNamedIndexedAndRGBColorsAndResets() {
        let output = TerminalOutput(
            "\u{1b}[0;1;92mPass\u{1b}[0;38;5;39;48;2;1;2;3m ž 界 é\u{1b}[m\n👩‍💻",
            format: .ansi
        )
        #expect(output.plainText == "Pass ž 界 é\n👩‍💻")
        #expect(output.runs == [
            .init(text: "Pass", style: .init(foreground: 0x33da7a, bold: true)),
            .init(text: " ž 界 é", style: .init(foreground: 0x00afff, background: 0x010203)),
            .init(text: "\n👩‍💻", style: .init()),
        ])
    }

    @Test func rendersColonColorsAlongsideLegacySgrAndConceal() {
        let input = "A\u{1b}[38:2::9:8:7;48;5;39;8mMuted\u{1b}[28;48:5:255mB\u{1b}[0mC"
        let output = TerminalOutput(input, format: .ansi)
        #expect(output.runs == [
            .init(text: "A", style: .init()),
            .init(text: "Muted", style: .init(foreground: 0x090807, background: 0x00afff, hidden: true)),
            .init(text: "B", style: .init(foreground: 0x090807, background: 0xeeeeee)),
            .init(text: "C", style: .init())
        ])
        for format: CaptureFormat? in [.ansi, .plain, nil] {
            let snapshot = TerminalOutput(input, format: format)
            #expect(snapshot.plainText == "A     BC")
            #expect(snapshot.speechExcerpt == "ABC")
        }
    }

    @Test func unsupportedColonFieldsPreserveFollowingStyles() {
        let input = "\u{1b}[4:3;38:2::999:4:5;1mBold\u{1b}[0m"
        let output = TerminalOutput(input, format: .ansi)
        #expect(output.runs == [.init(text: "Bold", style: .init(bold: true))])
    }

    @Test func escapeStringsAndNonStyleCommandsStayOutOfDisplayText() {
        let input = "A\u{1b}]52;c;clipboard-payload\u{7}\u{1b}[2J\u{1b}Pignored\u{1b}\\"
            + "\u{009D}title\u{009C}B\u{1b}[38;2;999;1;2mC\u{1b}["
        for format: CaptureFormat? in [.ansi, .plain, nil] {
            let output = TerminalOutput(input, format: format)
            #expect(output.runs == [.init(text: "ABC", style: .init())])
        }
    }

    @Test func appliesAdditionalStylesOnlyToAnsiCaptures() {
        let input = "\u{1b}[0;2;3;4;7;8;9;48;5;255mStyled\u{1b}[0m Plain"
        #expect(TerminalOutput(input, format: .ansi).runs == [
            .init(
                text: "Styled",
                style: .init(background: 0xeeeeee, dim: true, italic: true, underline: true,
                             inverse: true, hidden: true, strike: true)
            ),
            .init(text: " Plain", style: .init()),
        ])
        #expect(TerminalOutput(input, format: nil).plainText == "       Plain")
    }
}
