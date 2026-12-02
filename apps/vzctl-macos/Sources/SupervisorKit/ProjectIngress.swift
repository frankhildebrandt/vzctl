import Foundation

public struct ProjectIngress: Decodable, Sendable {
    public struct Endpoint: Decodable, Sendable {
        public let host: String
        public let url: String?

        public func webURL() throws -> URL {
            try HostLinks.webURL(url ?? "https://" + host)
        }
    }

    public struct Route: Decodable, Sendable, Identifiable {
        public let endpoint: Endpoint
        public let to: String?
        public let requires: [String]?
        public let alias: Endpoint?
        public var id: String { endpoint.host }

        private enum CodingKeys: String, CodingKey { case to, requires, alias }

        public init(from decoder: any Decoder) throws {
            endpoint = try Endpoint(from: decoder)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            to = try values.decodeIfPresent(String.self, forKey: .to)
            requires = try values.decodeIfPresent([String].self, forKey: .requires)
            alias = try values.decodeIfPresent(Endpoint.self, forKey: .alias)
        }
    }

    public let enabled: Bool
    public let routes: [Route]
}
