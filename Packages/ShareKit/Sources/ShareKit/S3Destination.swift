import Foundation
import SharedKit

public actor S3Destination: ShareDestination {
    private let config: ShareConfig
    private let parsedEndpoint: S3CompatibleHTTP.ParsedEndpoint?
    private let accessKey: String
    private let secretKey: String
    private let session: URLSession
    private let networkPolicy: NetworkPolicy
    private let uploadOptions: S3UploadOptions

    public init(
        config: ShareConfig,
        accessKey: String,
        secretKey: String,
        session: URLSession? = nil,
        networkPolicy: NetworkPolicy = .process,
        uploadOptions: S3UploadOptions = .default
    ) {
        self.config = config
        self.parsedEndpoint = config.endpoint.flatMap { S3CompatibleHTTP.parseEndpoint($0) }
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.session = session ?? ShareHTTP.defaultSession
        self.networkPolicy = networkPolicy
        self.uploadOptions = uploadOptions
    }

    public nonisolated func publicURL(for key: String) -> URL {
        config.publicURL(forObjectKey: config.objectKey(for: key))
    }

    public func upload(file: URL, key: String, contentType: String) async throws -> URL {
        let objectKey = config.objectKey(for: key)
        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: config.bucket,
            objectKey: objectKey,
            region: config.region,
            parsedEndpoint: parsedEndpoint
        )
        try await S3CompatibleHTTP.putObject(
            file: file,
            target: target,
            region: config.region,
            accessKeyId: accessKey,
            secretAccessKey: secretKey,
            contentType: contentType,
            session: session,
            networkPolicy: networkPolicy,
            options: uploadOptions
        )
        return config.publicURL(forObjectKey: objectKey)
    }

    public func delete(key: String) async throws {
        let objectKey = config.objectKey(for: key)
        let target = S3CompatibleHTTP.amazonS3Target(
            bucket: config.bucket,
            objectKey: objectKey,
            region: config.region,
            parsedEndpoint: parsedEndpoint
        )
        try await S3CompatibleHTTP.deleteObject(
            target: target,
            region: config.region,
            accessKeyId: accessKey,
            secretAccessKey: secretKey,
            session: session,
            networkPolicy: networkPolicy
        )
    }

    public func validateConfig() async throws {
        try await validateConfig(networkPolicy: networkPolicy)
    }
}
