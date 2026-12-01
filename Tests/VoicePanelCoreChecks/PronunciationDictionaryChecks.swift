import VoicePanelCore

let pronunciationDictionaryChecks: [CheckCase] = [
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
