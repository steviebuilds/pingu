import Foundation

struct ShareLink: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var artifactId: String
    var label: String
    var createdAt: Date
    var expiresAt: Date
    var lastUsedAt: Date?
    var useCount: Int

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        artifactId = (try? c.decodeIfPresent(String.self, forKey: .artifactId)) ?? ""
        label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? ""
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? .now
        expiresAt = (try? c.decodeIfPresent(Date.self, forKey: .expiresAt)) ?? .now
        lastUsedAt = try? c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        useCount = (try? c.decodeIfPresent(Int.self, forKey: .useCount)) ?? 0
    }

    private enum CodingKeys: String, CodingKey { case id, artifactId, label, createdAt, expiresAt, lastUsedAt, useCount }
}

struct ShareLinkList: Decodable, Sendable {
    var shares: [ShareLink]
}

struct ShareCreated: Decodable, Sendable {
    var share: ShareLink
    var url: String
}

struct ShareCreateBody: Encodable {
    var days: Int
    var label: String?
}
