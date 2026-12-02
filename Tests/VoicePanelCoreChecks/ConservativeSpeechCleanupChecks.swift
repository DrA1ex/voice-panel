import VoicePanelCore

let conservativeSpeechCleanupChecks: [CheckCase] = [
    CheckCase(name: "Russian hesitation preserves technical names") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: false)
        try expectEqual(
            cleanup.process("Эм, проверяем Qwen и SwiftUI."),
            "проверяем Qwen и SwiftUI."
        )
    },
    CheckCase(name: "English initial and internal hesitation") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: false)
        try expectEqual(
            cleanup.process("Um, check the API, uh, please."),
            "check the API, please."
        )
    },
    CheckCase(name: "uppercase acronym untouched") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: false)
        try expectEqual(
            cleanup.process("UM, check the API."),
            "UM, check the API."
        )
    },
    CheckCase(name: "intentional repetition and meaningful particles") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Да, да, это очень очень важно; как бы это сделать?"),
            "Да, да, это очень очень важно; как бы это сделать?"
        )
    },
    CheckCase(name: "numeric values preserved") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: false)
        try expectEqual(
            cleanup.process("Эм, сохранить 12.5 и 001."),
            "сохранить 12.5 и 001."
        )
    },
    CheckCase(name: "paths untouched") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Эм, /tmp/voice-panel.swift"),
            "Эм, /tmp/voice-panel.swift"
        )
    },
    CheckCase(name: "code untouched") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Um, let x = 5"),
            "Um, let x = 5"
        )
    },
    CheckCase(name: "quoted command untouched") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Say \"dictation comma\""),
            "Say \"dictation comma\""
        )
    },
    CheckCase(name: "explicit English punctuation") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Hello dictation comma world dictation period"),
            "Hello, world."
        )
    },
    CheckCase(name: "explicit Russian punctuation") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Привет диктовка запятая мир диктовка восклицательный знак"),
            "Привет, мир!"
        )
    },
    CheckCase(name: "Russian commands accept ASR punctuation and natural line aliases") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Привет диктовка, запятая, мир диктовка: точка."),
            "Привет, мир."
        )
        try expectEqual(
            cleanup.process("Первый диктовка перенос строки второй диктовка новый абзац. Третий"),
            "Первый\nвторой\n\nТретий"
        )
        try expectEqual(
            cleanup.process("диктовка маркер списка Один диктовка пункт списка Два"),
            "- Один\n- Два"
        )
        try expectEqual(cleanup.process("Нужны запятая и новая строка."), "Нужны запятая и новая строка.")
        try expectEqual(cleanup.process("1 диктовка, точка. 2"), "1 диктовка, точка. 2")
    },
    CheckCase(name: "explicit list") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("dictation bullet First dictation bullet Second"),
            "- First\n- Second"
        )
    },
    CheckCase(name: "explicit new line and paragraph") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Один диктовка новая строка два диктовка новый абзац три"),
            "Один\nдва\n\nтри"
        )
    },
    CheckCase(name: "no ambiguous decimal insertion") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("1 dictation period 2"),
            "1 dictation period 2"
        )
    },
    CheckCase(name: "already punctuated boundary fails closed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("hello, dictation comma world"),
            "hello, dictation comma world"
        )
    },
    CheckCase(name: "initial punctuation command fails closed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("dictation comma hello"),
            "dictation comma hello"
        )
    },
    CheckCase(name: "incomplete formatting command fails closed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("hello dictation new line"),
            "hello dictation new line"
        )
    },
    CheckCase(name: "disabled cleanup unchanged") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: false)
        try expectEqual(
            cleanup.process("Эм, привет диктовка точка"),
            "Эм, привет диктовка точка"
        )
    },
    CheckCase(name: "ordinary formatting words unchanged") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("We need a comma and a new line."),
            "We need a comma and a new line."
        )
    },
    CheckCase(name: "filler-only text unchanged") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("um,"),
            "um,"
        )
    },
    CheckCase(name: "technical symbols fail closed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Check 4K and C++ dictation period"),
            "Check 4K and C++ dictation period"
        )
    },
    CheckCase(name: "backtick code untouched") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Say `dictation comma`"),
            "Say `dictation comma`"
        )
    },
    CheckCase(name: "adjacent line and list commands") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("hello dictation new line dictation bullet item"),
            "hello\n- item"
        )
    },
]
