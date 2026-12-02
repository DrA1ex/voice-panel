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
        // Opt-in natural commands intentionally interpret ordinary mentions too.
        try expectEqual(cleanup.process("Нужны запятая и новая строка."), "Нужны, и\n")
        try expectEqual(
            ConservativeSpeechCleanup().process("Нужны запятая и новая строка."),
            "Нужны запятая и новая строка."
        )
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
    CheckCase(name: "ASR commas adjacent to spoken commands are absorbed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(cleanup.process("hello, dictation comma world"), "hello, world")
        try expectEqual(cleanup.process("Done, Comma, thanks."), "Done, thanks.")
        try expectEqual(cleanup.process("Один, перенос строки, два"), "Один\nдва")
    },
    CheckCase(name: "initial punctuation command fails closed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("dictation comma hello"),
            "dictation comma hello"
        )
    },
    CheckCase(name: "Trailing line command is supported; an empty bullet fails closed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(cleanup.process("hello dictation new line"), "hello\n")
        try expectEqual(cleanup.process("hello пункт списка"), "hello пункт списка")
    },
    CheckCase(name: "disabled cleanup unchanged") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: false)
        try expectEqual(
            cleanup.process("Эм, привет диктовка точка"),
            "Эм, привет диктовка точка"
        )
    },
    CheckCase(name: "Natural commands match whole phrases only when enabled") {
        let cleanup = ConservativeSpeechCleanup(formatsSpokenCommands: true)
        try expectEqual(cleanup.process("Привет запятая как дела вопросительный знак"), "Привет, как дела?")
        try expectEqual(cleanup.process("Первый. Новый абзац. Второй"), "Первый.\n\nВторой")
        try expectEqual(cleanup.process("Hello. New line. Next"), "Hello.\nNext")
        try expectEqual(cleanup.process("commas newline запятые точками"), "commas newline запятые точками")
        try expectEqual(ConservativeSpeechCleanup().process("Привет запятая мир"), "Привет запятая мир")
        try expectEqual(cleanup.process("1 запятая 2"), "1 запятая 2")
    },
    CheckCase(name: "Natural quotes and symbols preserve joining and reject incomplete commands") {
        let cleanup = ConservativeSpeechCleanup(formatsSpokenCommands: true)
        try expectEqual(cleanup.process("Он сказал открыть кавычки привет закрыть кавычки."), "Он сказал «привет».")
        try expectEqual(cleanup.process("He said open quote hi close quote."), "He said \"hi\".")
        try expectEqual(
            cleanup.process("Он сказал открыть кавычки привет закрыть кавычки точка"), "Он сказал «привет».")
        try expectEqual(cleanup.process("подчёркивание"), "_")
        try expectEqual(cleanup.process("запятая"), ",")
        try expectEqual(cleanup.process("хештег"), "#")
        try expectEqual(cleanup.process("Открыть кавычки привет"), "Открыть кавычки привет")
        try expectEqual(cleanup.process("my underscore variable"), "my_variable")
        try expectEqual(cleanup.process("тест дефис файл"), "тест-файл")
        try expectEqual(cleanup.process("хештег релиз"), "#релиз")
        try expectEqual(cleanup.process("путь /tmp запятая"), "путь /tmp запятая")
        try expectEqual(cleanup.process("Слово точка с запятой другое"), "Слово; другое")
    },
    CheckCase(name: "Filler-only speech produces no transcript") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        for text in ["um,", "Эм.", "э, м", "м", "Эээ эмм"] {
            try expectEqual(cleanup.process(text), "")
        }
        try expectEqual(ConservativeSpeechCleanup().process("Эм."), "Эм.")
    },
    CheckCase(name: "Unpunctuated and stretched hesitation sounds are removed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(cleanup.process("Привет э мир"), "Привет мир")
        try expectEqual(cleanup.process("Эээ эмм проверка"), "проверка")
        try expectEqual(cleanup.process("Привет, э, м, как дела"), "Привет, как дела")
        try expectEqual(cleanup.process("Привет эм. Дальше"), "Привет. Дальше")
        try expectEqual(cleanup.process("Привет, эм."), "Привет.")
        try expectEqual(cleanup.process("Привет эм"), "Привет")
        try expectEqual(cleanup.process("Qwen эээ SwiftUI"), "Qwen SwiftUI")
        try expectEqual(cleanup.process("5 м, потом 10 м высоты"), "5 м, потом 10 м высоты")
        try expectEqual(cleanup.process("эмблема эмитент эмулятор москва"), "эмблема эмитент эмулятор москва")
        try expectEqual(cleanup.process("Ну как бы да"), "Ну как бы да")
        try expectEqual(cleanup.process("Привет эм восклицательный знак"), "Привет!")
    },
    CheckCase(name: "Final model punctuation must not block a spoken command") {
        let cleanup = ConservativeSpeechCleanup(formatsSpokenCommands: true)
        try expectEqual(cleanup.process("Привет. Восклицательный знак."), "Привет!")
        try expectEqual(cleanup.process("Привет! Восклицательный знак!"), "Привет!")
        try expectEqual(cleanup.process("Привет восклицательный, знак."), "Привет!")
        try expectEqual(cleanup.process("Привет восклицательный  знак"), "Привет!")
        try expectEqual(cleanup.process("Восклицательный знак."), "!")
        try expectEqual(cleanup.process("Привет. Запятая мир."), "Привет, мир.")
        try expectEqual(cleanup.process("Hello. Exclamation mark."), "Hello!")
        try expectEqual(cleanup.process("1. запятая 2"), "1. запятая 2")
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
