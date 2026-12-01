import Foundation

struct DeviceRegistration: Encodable {
    var token: String
    var platform: String
    var bundleId: String
    var environment: String?
}

enum PushStatus: Equatable {
    /// Notifications are switched off in Settings.
    case off
    /// Waiting for APNs to hand over a device token.
    case waitingForToken
    /// Have a token; sending it to the server.
    case registering
    /// Server has the token and can send pushes.
    case registered
    /// Server has the token but can't send yet (no APNs key); local alerts stay on.
    case serverNotReady
    case failed(String)

    var description: String {
        switch self {
        case .off: "Off"
        case .waitingForToken: "Waiting for Apple"
        case .registering: "Registering…"
        case .registered: "On"
        case .serverNotReady: "Registered; server hasn't confirmed it can send"
        case .failed(let message): "Not registered: \(message)"
        }
    }
}

enum PushSupport {
    static var platform: String {
        #if os(macOS)
        "macos"
        #else
        "ios"
        #endif
    }

    static func hex(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    /// `development` or `production`, read from the embedded provisioning profile's
    /// aps-environment entitlement. nil if there's no profile (the server then decides).
    static func apsEnvironment() -> String? {
        #if os(macOS)
        let url: URL? = Bundle.main.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile")
        let key = "com.apple.developer.aps-environment"
        #else
        let url: URL? = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        let key = "aps-environment"
        #endif
        guard let url, let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else { return nil }
        return entitlements[key] as? String
    }

    /// Local alerts stop only when the server confirms it can send (`apnsConfigured: true`).
    /// A bare 204 keeps them on: without an APNs key the server stores devices but sends nothing,
    /// and a missed alert is worse than a duplicate.
    static func serverCanSend(_ response: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any] else { return false }
        for key in ["apnsConfigured", "apns", "pushEnabled"] {
            if let value = object[key] as? Bool { return value }
        }
        return false
    }
}
