import VoicePanelCore

let pronunciationDictionaryChecks: [CheckCase] = [
    CheckCase(name: "Editable replacement mapping round trips existing syntax") {
        let mapping = PronunciationDictionary.Mapping(alias: " кью вен ", canonical: " Qwen ")
        try expectEqual(mapping?.line, "кью вен => Qwen")
        try expectEqual(PronunciationDictionary.Mapping(line: mapping?.line ?? ""), mapping)
        try expectEqual(PronunciationDictionary(mapping?.line ?? "", enabled: true).replacing(in: "Кью вен"), "Qwen")
        try expectEqual(PronunciationDictionary.Mapping(alias: "a => b", canonical: "c"), nil)
        try expectEqual(PronunciationDictionary.Mapping(alias: "a", canonical: "b\nc"), nil)
        try expectEqual(PronunciationDictionary.Mapping(line: "bad => line => extra"), nil)
    },
    CheckCase(name: "mixed Russian and English technical vocabulary") {
        let dictionary = PronunciationDictionary("кью вен => Qwen\nсвифт ю ай => SwiftUI", enabled: true)
        try expectEqual(
            dictionary.replacing(in: "Кью вен, свифт ю ай!"),
            "Qwen, SwiftUI!"
        )
    },
    CheckCase(name: "word and technical identifier boundaries") {
        let dictionary = PronunciationDictionary("git => GitHub", enabled: true)
        try expectEqual(
            dictionary.replacing(in: "digit git git-lfs git.swift /git git+1 git."),
            "digit GitHub git-lfs git.swift /git git+1 GitHub."
        )
    },
    CheckCase(name: "dotfiles and email or code tokens are protected") {
        let dictionary = PronunciationDictionary("git => GitHub", enabled: true)
        try expectEqual(
            dictionary.replacing(in: ".git git@example.com user@git $git key:git git:key git#1 git. git: next"),
            ".git git@example.com user@git $git key:git git:key git#1 GitHub. GitHub: next"
        )
    },
    CheckCase(name: "explicit dot-prefixed alias remains literal") {
        let dictionary = PronunciationDictionary(".net => .NET", enabled: true)
        try expectEqual(dictionary.replacing(in: ".net, example.net .net/path"), ".NET, example.net .net/path")
    },
    CheckCase(name: "numeric substrings and leading decimal point are protected") {
        let dictionary = PronunciationDictionary("5 => five", enabled: true)
        try expectEqual(dictionary.replacing(in: ".5 1.5 50 -5 5."), ".5 1.5 50 -5 five.")
    },
    CheckCase(name: "combining mark prevents replacement of a word prefix") {
        let dictionary = PronunciationDictionary("cafe => CAFÉ", enabled: true)
        try expectEqual(dictionary.replacing(in: "cafe\u{301} cafe"), "cafe\u{301} CAFÉ")
    },
    CheckCase(name: "non-cascading replacements") {
        let dictionary = PronunciationDictionary("foo => Bar\nbar => Baz", enabled: true)
        try expectEqual(
            dictionary.replacing(in: "foo bar"),
            "Bar Baz"
        )
    },
    CheckCase(name: "conflicting aliases ignored") {
        let dictionary = PronunciationDictionary("foo => X\nFOO => Y", enabled: true)
        try expectEqual(
            dictionary.replacing(in: "foo FOO"),
            "foo FOO"
        )
    },
    CheckCase(name: "longest alias at the same start wins") {
        let dictionary = PronunciationDictionary("foo => A\nfoo bar => B", enabled: true)
        try expectEqual(
            dictionary.replacing(in: "foo bar foo"),
            "B A"
        )
    },
    CheckCase(name: "disabled vocabulary replacements preserve input") {
        let dictionary = PronunciationDictionary("foo => A", enabled: false)
        try expectEqual(
            dictionary.replacing(in: "foo"),
            "foo"
        )
    },
    CheckCase(name: "malformed mappings ignored") {
        let dictionary = PronunciationDictionary("=> X\nfoo =>\na => b => c", enabled: true)
        try expectEqual(
            dictionary.replacing(in: "foo a"),
            "foo a"
        )
    },
    CheckCase(name: "literal punctuation in aliases") {
        let dictionary = PronunciationDictionary("c++ => C++", enabled: true)
        try expectEqual(
            dictionary.replacing(in: "c++ c+++"),
            "C++ c+++"
        )
    },
    CheckCase(name: "Unicode ranges remain intact") {
        let dictionary = PronunciationDictionary("кью вен => Qwen", enabled: true)
        try expectEqual(
            dictionary.replacing(in: "👋 кью вен. кью вен"),
            "👋 Qwen. Qwen"
        )
    },
    CheckCase(name: "literal replacement characters") {
        let dictionary = PronunciationDictionary("one => $1", enabled: true)
        try expectEqual(
            dictionary.replacing(in: "one"),
            "$1"
        )
    },
]
