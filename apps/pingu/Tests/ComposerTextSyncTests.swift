import Foundation

@main
struct ComposerTextSyncTests {
    static func main() {
        let cases: [(String, ComposerTextSync, ComposerTextSync)] = [
            ("send clears over marked text",
             ComposerTextSync.decide(binding: "", lastSynced: "Just make it bro", shown: "Just make it bro", hasMarkedText: true),
             .discardMarkedTextAndApply),
            ("composition ahead of the binding is left alone",
             ComposerTextSync.decide(binding: "Xin ", lastSynced: "Xin ", shown: "Xin việ", hasMarkedText: true),
             .leave),
            ("outside text without marked text applies",
             ComposerTextSync.decide(binding: "restored draft", lastSynced: "", shown: "", hasMarkedText: false),
             .apply),
        ]
        let writes: [(String, Bool, Bool)] = [
            ("typing writes to the binding",
             ComposerTextSync.viewEditMayWrite(binding: "Yeah I have", lastSynced: "Yeah I have"), true),
            ("an autocorrection committed after send doesn't bring the text back",
             ComposerTextSync.viewEditMayWrite(binding: "", lastSynced: "cause youre running slow"), false),
            ("an accepted prediction doesn't overwrite a restored draft",
             ComposerTextSync.viewEditMayWrite(binding: "restored draft", lastSynced: "Thanks for the quick upd"), false),
        ]
        var failed = 0
        for (name, got, want) in writes {
            if got != want { failed += 1 }
            print("\(got == want ? "PASS" : "FAIL") \(name) (\(got))")
        }
        for (name, got, want) in cases {
            if got != want { failed += 1 }
            print("\(got == want ? "PASS" : "FAIL") \(name) (\(got))")
        }
        if failed > 0 { print("\(failed) failed"); exit(1) }
        print("all passed")
    }
}
