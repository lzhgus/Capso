import Foundation

public struct CloudConfiguration: Sendable {
    let server: URL

    public init?(bundle: Bundle = .main) {
        self.init(values: bundle.infoDictionary ?? [:])
    }

    init?(values: [String: Any]) {
        guard let text = (values["CapsoCloudURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.contains("$("), !text.contains("${"),
              text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let parts = URLComponents(string: text), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.path.isEmpty || parts.path == "/",
              let url = parts.url else { return nil }
        server = url
    }
}
