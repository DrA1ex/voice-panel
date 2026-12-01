import Foundation
import VoicePanelCore

private let scriptInput = "Проверяем Qwen и SwiftUI 12.5 /tmp/test.swift"

private func scriptConfiguration(_ command: String, timeout: Int = 2_000) -> CustomOutputTransformation.Configuration {
    var configuration = CustomOutputTransformation.Configuration()
    configuration.enabled = true
    configuration.allowsExecutable = true
    configuration.executablePath = "/bin/sh"
    configuration.arguments = ["-c", command]
    configuration.timeoutMilliseconds = timeout
    configuration.protectedTerms = ["Qwen"]
    return configuration
}

private func checkScript(
    _ command: String,
    outcome: CustomOutputTransformation.Outcome,
    expected: String = scriptInput,
    timeout: Int = 2_000
) throws {
    let result = LocalOutputScriptRunner.run(
        original: scriptInput,
        configuration: scriptConfiguration(command, timeout: timeout)
    )
    try expectEqual(result.outcome, outcome)
    try expectEqual(result.original, scriptInput)
    try expectEqual(result.text, expected)
}

let customOutputTransformationChecks: [CheckCase] = [
    CheckCase(name: "output script approval covers only the reviewed command") {
        var reviewed = scriptConfiguration("cat")
        reviewed.enabled = false
        reviewed.allowsExecutable = false
        var current = reviewed
        try expect(current.canAuthorizeExecutable(matching: reviewed), "unchanged command rejected")
        current.executablePath = "/bin/cat"
        try expect(!current.canAuthorizeExecutable(matching: reviewed), "different path approved")
        current = reviewed
        current.arguments = ["cat", "-c"]
        try expect(!current.canAuthorizeExecutable(matching: reviewed), "reordered arguments approved")
        current = reviewed
        current.arguments.append("")
        try expect(!current.canAuthorizeExecutable(matching: reviewed), "extra empty argument approved")
        current = reviewed
        current.protectedTerms = ["different vocabulary"]
        try expect(current.canAuthorizeExecutable(matching: reviewed), "unrelated setting invalidated command")
    },
    CheckCase(name: "output script consent compares path and argument bytes") {
        let composed = "\u{e9}"
        let decomposed = "e\u{301}"
        try expectEqual(composed, decomposed)
        var reviewed = scriptConfiguration("cat")
        reviewed.executablePath = "/tmp/" + composed
        reviewed.arguments = [composed]
        var current = reviewed
        current.executablePath = "/tmp/" + decomposed
        try expect(!current.canAuthorizeExecutable(matching: reviewed), "different path bytes approved")
        try expect(current != reviewed, "snapshot equality ignored path bytes")
        current = reviewed
        current.arguments = [decomposed]
        try expect(!current.canAuthorizeExecutable(matching: reviewed), "different argument bytes approved")
        try expect(current != reviewed, "snapshot equality ignored argument bytes")
    },
    CheckCase(name: "invalid executable cannot receive trust approval") {
        var command = scriptConfiguration("cat")
        for path in ["cat", "/bin/cat\0suffix"] {
            command.executablePath = path
            try expect(!command.canAuthorizeExecutable(matching: command), "invalid path approved")
        }
        command.executablePath = "/bin/cat"
        command.arguments = ["\0"]
        try expect(!command.canAuthorizeExecutable(matching: command), "NUL argument approved")
    },
    CheckCase(name: "custom script exact UTF-8 round trip") {
        try checkScript("cat", outcome: .applied)
    },
    CheckCase(name: "custom script nonzero exit preserves source") {
        try checkScript("cat; exit 1", outcome: .failed)
    },
    CheckCase(name: "custom script timeout returns original before natural exit") {
        let start = ContinuousClock.now
        try checkScript("sleep 5", outcome: .timedOut, timeout: 200)
        try expect(start.duration(to: .now) < .seconds(4), "deadline did not stop the sleeping process")
    },
    CheckCase(name: "custom script process group timeout ignores TERM handler") {
        let start = ContinuousClock.now
        try checkScript("trap '' TERM; sleep 5 & wait", outcome: .timedOut, timeout: 200)
        try expect(start.duration(to: .now) < .seconds(4), "deadline did not stop child process group")
    },
    CheckCase(name: "timed out script cannot leave an ordinary descendant writing output") {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = directory.appendingPathComponent("started")
        let marker = directory.appendingPathComponent("late-write")
        var configuration = scriptConfiguration(
            "printf started > \"$1\"; (sleep 1; printf late > \"$2\") & wait", timeout: 500)
        configuration.arguments += ["test", started.path, marker.path]
        let result = LocalOutputScriptRunner.run(original: scriptInput, configuration: configuration)
        try expectEqual(result.outcome, .timedOut)
        try expect(FileManager.default.fileExists(atPath: started.path), "test child never started")
        Thread.sleep(forTimeInterval: 1.2)
        try expect(!FileManager.default.fileExists(atPath: marker.path), "timed out descendant continued writing")
    },
    CheckCase(name: "custom script preserves numbers and configured terms") {
        try checkScript(
            "printf 'Changed Qwen and SwiftUI 12.5 /tmp/test.swift'",
            outcome: .applied,
            expected: "Changed Qwen and SwiftUI 12.5 /tmp/test.swift"
        )
    },
    CheckCase(name: "custom script changed number rejected") {
        try checkScript("printf 'Changed Qwen and SwiftUI 15 /tmp/test.swift'", outcome: .rejected)
    },
    CheckCase(name: "custom script changed technical identifier rejected") {
        try checkScript("printf 'Changed Qwen and Swift 12.5 /tmp/test.swift'", outcome: .rejected)
    },
    CheckCase(name: "custom script missing configured term rejected") {
        try checkScript("printf 'Changed other and SwiftUI 12.5 /tmp/test.swift'", outcome: .rejected)
    },
    CheckCase(name: "custom script changed path rejected") {
        try checkScript("printf 'Changed Qwen and SwiftUI 12.5 /tmp/new.swift'", outcome: .rejected)
    },
    CheckCase(name: "custom script leading decimal point cannot disappear") {
        let config = scriptConfiguration("cat")
        let result = CustomOutputTransformation.evaluate(original: "Value .5", configuration: config) {
            .success(Data("Value 5".utf8))
        }
        try expectEqual(result.outcome, .rejected)
        try expectEqual(result.text, "Value .5")
    },
    CheckCase(name: "custom script relative path cannot become absolute") {
        let config = scriptConfiguration("cat")
        let result = CustomOutputTransformation.evaluate(original: "Use ./file", configuration: config) {
            .success(Data("Use /file".utf8))
        }
        try expectEqual(result.outcome, .rejected)
        try expectEqual(result.text, "Use ./file")
    },
    CheckCase(name: "custom script dotfile cannot lose its leading dot") {
        let config = scriptConfiguration("cat")
        let result = CustomOutputTransformation.evaluate(original: "Read .env", configuration: config) {
            .success(Data("Read env".utf8))
        }
        try expectEqual(result.outcome, .rejected)
        try expectEqual(result.text, "Read .env")
    },
    CheckCase(name: "custom script protects exact Unicode path and identifier bytes") {
        let config = scriptConfiguration("cat")
        let tokens = [
            ("/tmp/\u{e9}.txt", "/tmp/e\u{301}.txt"),
            ("Caf\u{e9}ID", "Cafe\u{301}ID"),
        ]
        for (composed, decomposed) in tokens {
            try expectEqual(composed, decomposed)
            try expect(!composed.utf8.elementsEqual(decomposed.utf8), "Fixture must differ in bytes")
            let original = "Read " + composed
            let candidate = "Open " + decomposed
            let result = CustomOutputTransformation.evaluate(original: original, configuration: config) {
                .success(Data(candidate.utf8))
            }
            try expectEqual(result.outcome, .rejected)
            try expect(result.text.utf8.elementsEqual(original.utf8), "Fallback changed protected bytes")

            let preserved = "Open " + composed
            let allowed = CustomOutputTransformation.evaluate(original: original, configuration: config) {
                .success(Data(preserved.utf8))
            }
            try expectEqual(allowed.outcome, .applied)
            try expect(allowed.text.utf8.elementsEqual(preserved.utf8), "Unchanged protected token was rejected")
        }
    },
    CheckCase(name: "custom script policy permits normalization of unprotected prose") {
        let original = "cafe\u{301}"
        let candidate = "caf\u{e9}"
        let config = scriptConfiguration("cat")
        let result = CustomOutputTransformation.evaluate(original: original, configuration: config) {
            .success(Data(candidate.utf8))
        }
        try expectEqual(result.outcome, .applied)
        try expect(result.text.utf8.elementsEqual(candidate.utf8), "Ordinary prose normalization was rejected")
    },
    CheckCase(name: "custom script invalid UTF-8 rejected") {
        try checkScript("printf '\\377'", outcome: .rejected)
    },
    CheckCase(name: "custom script empty output rejected") {
        try checkScript("printf ' '", outcome: .rejected)
    },
    CheckCase(name: "custom script output cap prevents unbounded reads") {
        try checkScript("yes a", outcome: .failed)
    },
    CheckCase(name: "custom script disabled does not invoke executor") {
        var configuration = scriptConfiguration("exit 1")
        configuration.enabled = false
        var invoked = false
        let result = CustomOutputTransformation.evaluate(original: scriptInput, configuration: configuration) {
            invoked = true
            return .failed
        }
        try expect(!invoked, "disabled executor invoked")
        try expectEqual(result.outcome, .disabled)
        try expectEqual(result.text, scriptInput)
    },
    CheckCase(name: "custom script explicit executable consent required") {
        var configuration = scriptConfiguration("exit 1")
        configuration.allowsExecutable = false
        var invoked = false
        let result = CustomOutputTransformation.evaluate(original: scriptInput, configuration: configuration) {
            invoked = true
            return .failed
        }
        try expect(!invoked, "unapproved executor invoked")
        try expectEqual(result.outcome, .consentRequired)
        try expectEqual(result.text, scriptInput)
    },
    CheckCase(name: "custom script cancellation during execution preserves input") {
        let start = ContinuousClock.now
        let result = LocalOutputScriptRunner.run(
            original: scriptInput,
            configuration: scriptConfiguration("sleep 5", timeout: 2_000),
            isCancelled: { start.duration(to: .now) > .milliseconds(50) }
        )
        try expectEqual(result.outcome, .cancelled)
        try expectEqual(result.text, scriptInput)
        try expect(start.duration(to: .now) < .seconds(4), "cancellation did not stop child")
    },
    CheckCase(name: "custom script cancellation before execution") {
        let result = LocalOutputScriptRunner.run(
            original: scriptInput,
            configuration: scriptConfiguration("sleep 5"),
            isCancelled: { true }
        )
        try expectEqual(result.outcome, .cancelled)
        try expectEqual(result.text, scriptInput)
    },
    CheckCase(name: "custom script large bidirectional transfer does not deadlock") {
        let text = String(repeating: "hello ", count: 10_000)
        let result = LocalOutputScriptRunner.run(original: text, configuration: scriptConfiguration("cat"))
        try expectEqual(result.outcome, .applied)
        try expectEqual(result.text, text)
    },
    CheckCase(name: "custom script relative executable rejected before invocation") {
        var configuration = scriptConfiguration("cat")
        configuration.executablePath = "cat"
        var invoked = false
        let result = CustomOutputTransformation.evaluate(original: scriptInput, configuration: configuration) {
            invoked = true
            return .failed
        }
        try expect(!invoked, "relative executable invoked")
        try expectEqual(result.outcome, .invalidConfiguration)
        try expectEqual(result.text, scriptInput)
    },
    CheckCase(name: "custom script transcript is not interpreted as shell input") {
        var configuration = scriptConfiguration("cat")
        configuration.executablePath = "/bin/cat"
        configuration.arguments = []
        let text = "$(echo unexpected) ; 12.5 Qwen"
        let result = LocalOutputScriptRunner.run(original: text, configuration: configuration)
        try expectEqual(result.outcome, .applied)
        try expectEqual(result.text, text)
    },
]
