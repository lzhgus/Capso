import Foundation
import SharedKit

public actor TencentCOSDestination: ShareDestination {
    private let config: ShareConfig
    private let host: String
    private let secretID: String
    private let secretKey: String
    private let session: URLSession
    private let networkPolicy: NetworkPolicy

    public init(
        config: ShareConfig,
        secretID: String,
        secretKey: String,
        session: URLSession? = nil,
        networkPolicy: NetworkPolicy = .process
    ) {
        self.config = config
        self.host = "\(config.bucket).cos.\(config.region).myqcloud.com"
        self.secretID = secretID
        self.secretKey = secretKey
        self.session = session ?? ShareHTTP.defaultSession
        self.networkPolicy = networkPolicy
    }

    public nonisolated func publicURL(for key: String) -> URL {
        config.publicURL(forObjectKey: config.objectKey(for: key))
    }

    public func upload(file: URL, key: String, contentType: String) async throws -> URL {
        let objectKey = config.objectKey(for: key)
        let request = try signedRequest(method: "PUT", objectKey: objectKey, contentType: contentType)
        try await ShareHTTP.upload(request: request, file: file, session: session, networkPolicy: networkPolicy)
        return config.publicURL(forObjectKey: objectKey)
    }

    public func delete(key: String) async throws {
        let objectKey = config.objectKey(for: key)
        let request = try signedRequest(method: "DELETE", objectKey: objectKey, contentType: nil)
        try await ShareHTTP.data(request: request, session: session, networkPolicy: networkPolicy)
    }

    public func validateConfig() async throws {
        try await validateConfig(networkPolicy: networkPolicy)
    }

    private func signedRequest(method: String, objectKey: String, contentType: String?) throws -> URLRequest {
        let encodedKey = ShareConfig.encodeObjectKey(objectKey)
        guard let url = URL(string: "https://\(host)/\(encodedKey)") else {
            throw ShareError.notConfigured
        }

        let now = Int(Date().timeIntervalSince1970)
        let keyTime = "\(now);\(now + 3600)"
        let signKey = ShareSigning.hmacSHA1Hex(key: secretKey, message: keyTime)
        let httpString = "\(method.lowercased())\n/\(encodedKey)\n\n\n"
        let stringToSign = "sha1\n\(keyTime)\n\(ShareSigning.sha1Hex(httpString))\n"
        let signature = ShareSigning.hmacSHA1Hex(key: signKey, message: stringToSign)
        let authorization = "q-sign-algorithm=sha1"
            + "&q-ak=\(secretID)"
            + "&q-sign-time=\(keyTime)"
            + "&q-key-time=\(keyTime)"
            + "&q-header-list="
            + "&q-url-param-list="
            + "&q-signature=\(signature)"

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(host, forHTTPHeaderField: "Host")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return request
    }
}
