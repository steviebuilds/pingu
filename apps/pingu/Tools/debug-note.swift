// Posts a Pingu debug notification (a Debug build running with -PinguDebugHooks YES; see install-mac.sh --debug-hooks).
// Usage: swift Tools/debug-note.swift <snapshot|select|ask|delete|resize|appearance> <argument>
import Foundation

let args = CommandLine.arguments.dropFirst()
guard let name = args.first else { print("usage: debug-note <name> <arg>"); exit(2) }
let argument = args.dropFirst().first ?? ""
let env = ProcessInfo.processInfo.environment
// PINGU_HOOK_TAG=x talks only to a copy launched with -PinguDebugHookTag x (two test copies can then run at once).
let tag = env["PINGU_HOOK_TAG"].flatMap { $0.isEmpty ? nil : $0 + "." } ?? ""

func bundleID() -> String {
    if let id = env["PINGU_BUNDLE_ID"], !id.isEmpty { return id }
    let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    for dir in [project, URL(fileURLWithPath: FileManager.default.currentDirectoryPath)] {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("Config/Local.xcconfig"), encoding: .utf8) else { continue }
        for line in text.split(separator: "\n") where line.hasPrefix("PINGU_BUNDLE_PREFIX") {
            let prefix = line.split(separator: "=", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? ""
            if !prefix.isEmpty { return prefix + ".pingu" }
        }
    }
    FileHandle.standardError.write(Data("debug-note: no Config/Local.xcconfig; set PINGU_BUNDLE_ID\n".utf8))
    exit(2)
}

DistributedNotificationCenter.default().postNotificationName(
    Notification.Name("\(bundleID()).debug.\(tag)\(name)"), object: argument, userInfo: nil, deliverImmediately: true)
RunLoop.current.run(until: Date().addingTimeInterval(0.3))
