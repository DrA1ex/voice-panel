import VoicePanelCore

let conservativeSpeechCleanupChecks: [CheckCase] = [
    CheckCase(name: "Hesitation cleanup preserves Russian words and intentional repetitions") {
        let input =
            "это тест хезитейшн собственно это самое я думаю что "
            + "короче давай еще раз попробуем "
            + "ну ну да слушай да да да да да да я согласен"
        for language in ["ru", "auto"] {
            let cleanup = ConservativeSpeechCleanup(removesFillers: true, languageCode: language)
            try expectEqual(cleanup.process(input), input)
            for literal in [
                "Если этот путь короче, давай выберем его.",
                "Это самое я и хотел проверить.",
                "Ну, ну, нет, так не получится.",
                "Слушай, да, да, да, это важно.",
                "Да, да, да, да!",
                "Я я я хотел сказать",
                "Как бы это сделать?",
                "Собственно говоря, это верно.",
                "5 м, потом 10 м высоты",
                "5 мм, потом 10 мм длины",
                "Размер в мм.",
                "Укажи размер в м.",
            ] {
                try expectEqual(cleanup.process(literal), literal)
            }
            try expectEqual(
                cleanup.process("Эм, короче, давай проверим."),
                "Короче, давай проверим.")
            try expectEqual(
                cleanup.process("Я э-э-э думаю что ммм это верно"),
                "Я думаю что это верно")
            try expectEqual(cleanup.process("Э-э-м, проверка."), "Проверка.")
            try expectEqual(cleanup.process("М-м-м, проверка."), "Проверка.")
            try expectEqual(cleanup.process("Мм, проверка."), "Проверка.")
            try expectEqual(cleanup.process("Эм, 5 мм"), "5 мм")
        }
        let english = ConservativeSpeechCleanup(removesFillers: true, languageCode: "en")
        try expectEqual(english.process("Um, well, I think you know it works."), "Well, I think you know it works.")
        try expectEqual(english.process("Yes yes yes yes."), "Yes yes yes yes.")
    },
    CheckCase(name: "Russian hesitation preserves technical names") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: false)
        try expectEqual(
            cleanup.process("Эм, проверяем Qwen и SwiftUI."),
            "Проверяем Qwen и SwiftUI."
        )
    },
    CheckCase(name: "English initial and internal hesitation") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: false)
        try expectEqual(
            cleanup.process("Um, check the API, uh, please."),
            "Check the API, please."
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
            "Сохранить 12.5 и 001."
        )
    },
    CheckCase(name: "paths remain intact while surrounding fillers are removed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Эм, /tmp/voice-panel.swift"),
            "/tmp/voice-panel.swift"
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
        try expectEqual(cleanup.process("путь /tmp запятая"), "путь /tmp,")
        try expectEqual(cleanup.process("Слово точка с запятой другое"), "Слово; другое")
    },
    CheckCase(name: "Filler-only speech produces no transcript") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        for text in ["um,", "Эм.", "э, м", "м", "Эээ эмм", "Um\n", "Эм\n\n"] {
            try expectEqual(cleanup.process(text), "")
        }
        try expectEqual(ConservativeSpeechCleanup().process("Эм."), "Эм.")
    },
    CheckCase(name: "Unpunctuated and stretched hesitation sounds are removed") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(cleanup.process("Привет э мир"), "Привет мир")
        try expectEqual(cleanup.process("Эээ эмм проверка"), "Проверка")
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
    CheckCase(name: "technical symbols permit surrounding spoken formatting") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Check 4K and C++ dictation period"),
            "Check 4K and C++."
        )
    },
    CheckCase(name: "backtick code untouched") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("Say `dictation comma`"),
            "Say `dictation comma`"
        )
    },
    CheckCase(name: "Hex filler reference cases preserve spacing, punctuation and sentence case") {
        let en = ConservativeSpeechCleanup(removesFillers: true, languageCode: "en-US")
        for (input, expected) in [
            ("So, um, we should go.", "So, we should go."),
            ("I think uh we should go.", "I think we should go."),
            ("I think, um.", "I think."),
            ("Well umm... maybe", "Well maybe"),
            ("It was, er, erm, fine", "It was, fine"),
            ("Done, uh", "Done"),
            ("(um, aside)", "(aside)"),
            ("Um, so I think", "So I think"),
            ("Hello. Uh, we left. Ah. Then", "Hello. We left. Then"),
            ("Uh, um, okay", "Okay"),
            ("First line.\nUm, second", "First line.\nSecond"),
            ("one um\ntwo", "one\ntwo"),
            ("Uhura said uh-huh.", "Uhura said uh-huh."),
            ("UM and ER are acronyms.", "UM and ER are acronyms."),
        ] {
            try expectEqual(en.process(input), expected, input)
        }
        for language in ["auto", "de", "pt"] {
            let cleanup = ConservativeSpeechCleanup(removesFillers: true, languageCode: language)
            try expectEqual(cleanup.process("Er kommt um acht Uhr."), "Er kommt um acht Uhr.")
            try expectEqual(cleanup.process("Eu quero um café."), "Eu quero um café.")
        }
        let ru = ConservativeSpeechCleanup(removesFillers: true, languageCode: "ru-RU")
        try expectEqual(ru.process("Эм, проверяем Qwen."), "Проверяем Qwen.")
        try expectEqual(ru.process("Один эээ... два"), "Один два")
        try expectEqual(ru.process("5 м, потом 10 м высоты"), "5 м, потом 10 м высоты")
        try expectEqual(
            ConservativeSpeechCleanup(removesFillers: true, languageCode: "auto").process("Эм, проверка"),
            "Проверка")
    },
    CheckCase(name: "Hex spoken formatting reference cases") {
        let cleanup = ConservativeSpeechCleanup(formatsSpokenCommands: true)
        for (input, expected) in [
            ("a NEW LINE new line b", "a\n\nb"),
            ("He said, Open quote, hello, close quote, and left.", "He said, \"hello\", and left."),
            ("He said quote hello unquote.", "He said \"hello\"."),
            ("Quote, something, unquote, and more", "\"something\", and more"),
            ("open quote a close quote and quote b unquote", "\"a\" and \"b\""),
            ("quote unquote experts", "quote unquote experts"),
            ("Can I get a quote for this", "Can I get a quote for this"),
            ("Hola. Nuevo párrafo. Adiós.", "Hola.\n\nAdiós."),
            ("uno, nueva línea, dos", "uno\ndos"),
            ("mi Guión Bajo variable", "mi_variable"),
            ("a comma comma b", "a,, b"),
            ("a,comma,b", "a, b"),
            ("a comma... b", "a, b"),
            ("The newline character", "The newline character"),
            ("a new liner", "a new liner"),
        ] {
            try expectEqual(cleanup.process(input), expected, input)
        }
    },
    CheckCase(name: "Protected spans preserve original bytes without blocking surrounding commands") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true, languageCode: "ru")
        let decomposed = "cafe\u{301}_file"
        for (input, expected) in [
            ("Эм, открой /tmp/файл восклицательный знак", "Открой /tmp/файл!"),
            ("visit https://example.com/a_b comma then stop", "visit https://example.com/a_b, then stop"),
            ("say \"comma\" comma then go", "say \"comma\", then go"),
            ("quote /tmp unquote", "\"/tmp\""),
            ("quote hello unquote C++", "\"hello\" C++"),
            ("Check " + decomposed + " comma yes", "Check " + decomposed + ", yes"),
            ("Check C++. Exclamation mark.", "Check C++!"),
            ("Check SwiftUI. Exclamation mark.", "Check SwiftUI!"),
            ("5.5 м, потом 10 м высоты", "5.5 м, потом 10 м высоты"),
            ("1.2 period 3", "1.2 period 3"),
            ("comma\u{301} then go", "comma\u{301} then go"),
            ("Say \"comma", "Say \"comma"),
            ("a / comma b", "a / comma b"),
        ] {
            try expectEqual(Array(cleanup.process(input).utf8), Array(expected.utf8), input)
        }
    },
    CheckCase(name: "Spoken parentheses and adjacent commands share final formatting") {
        let cleanup = ConservativeSpeechCleanup(formatsSpokenCommands: true)
        for (input, expected) in [
            ("Это открыть скобку тест закрыть скобку точка", "Это (тест)."),
            ("Say open parenthesis one comma two close parenthesis period", "Say (one, two)."),
            ("Открыть круглую скобку /tmp/файл закрыть круглую скобку", "(/tmp/файл)"),
            ("One. Open parenthesis, two, close parenthesis. Three.", "One. (two). Three."),
            ("Open parenthesis without a closing command", "Open parenthesis without a closing command"),
            ("Close parenthesis alone", "Close parenthesis alone"),
            ("продолжение многоточие", "продолжение…"),
            ("new line", "\n"),
            ("новый абзац", "\n\n"),
            ("new line Next new line", "\nNext\n"),
        ] {
            try expectEqual(cleanup.process(input), expected, input)
        }
    },
    CheckCase(name: "Filler-only speech is distinct from commands, empty input and meaningful text") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true, languageCode: "ru")
        for text in ["Эм.", "э, м", "Эээ эмм", "Эм\n\n"] {
            try expect(cleanup.isFillerOnly(text), text)
        }
        for text in ["", " ", "5 м", "Эм, Qwen", "новая строка", "\"эм\""] {
            try expect(!cleanup.isFillerOnly(text), text)
        }
        try expect(!ConservativeSpeechCleanup().isFillerOnly("Эм."), "disabled cleanup classified speech as filler")
        let en = ConservativeSpeechCleanup(removesFillers: true, languageCode: "en")
        try expect(en.isFillerOnly("Um, uh..."), "English filler-only speech was not detected")
        try expect(!en.isFillerOnly("UM"), "uppercase acronym was classified as filler")
        try expect(
            !ConservativeSpeechCleanup(removesFillers: true, languageCode: "auto").isFillerOnly("um"),
            "ambiguous Latin word was classified as filler in auto mode")
    },
    CheckCase(name: "Opt-in spoken boundary line breaks survive output normalization") {
        try expectEqual(ConservativeSpeechCleanup.deliveryText("\nHello\n\n", preservesLineBreaks: true), "\nHello\n\n")
        try expectEqual(ConservativeSpeechCleanup.deliveryText("\nHello\n\n", preservesLineBreaks: false), "Hello")
        try expectEqual(ConservativeSpeechCleanup.deliveryText("\n", preservesLineBreaks: true), "\n")
        try expectEqual(ConservativeSpeechCleanup.deliveryText(" ", preservesLineBreaks: true), "")
    },
    CheckCase(name: "Vocabulary replacements follow spoken cleanup without reinterpreting canonical terms") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: true, formatsSpokenCommands: true, languageCode: "ru")
        let dictionary = PronunciationDictionary("кью вен => Qwen\nзамена => comma", enabled: true)
        try expectEqual(
            dictionary.replacing(in: cleanup.process("Эм, кью вен запятая замена восклицательный знак")),
            "Qwen, comma!"
        )
        try expectEqual(dictionary.replacing(in: cleanup.process("кью вен новая строка")), "Qwen\n")
    },
    CheckCase(name: "adjacent line and list commands") {
        let cleanup = ConservativeSpeechCleanup(removesFillers: false, formatsSpokenCommands: true)
        try expectEqual(
            cleanup.process("hello dictation new line dictation bullet item"),
            "hello\n- item"
        )
    },
]
