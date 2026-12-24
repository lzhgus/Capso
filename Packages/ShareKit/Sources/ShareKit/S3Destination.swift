import Foundation
import SharedKit

public actor S3Destination: ShareDestination {
    private let core: S3CompatibleDestinationCore

    public init(
        config: ShareConfig,
        accessKey: String,
        secretKey: String,
        session: URLSession? = nil,
        networkPolicy: NetworkPolicy = .process,
        uploadOptions: S3UploadOptions = .default
    ) {
        let bucket = config.bucket
        let region = config.region
        let parsedEndpoint = config.endpoint.flatMap(S3CompatibleHTTP.parseEndpoint)
        self.core = S3CompatibleDestinationCore(
            config: config,
            region: region,
            accessKey: accessKey,
            secretKey: secretKey,
            session: session ?? ShareHTTP.defaultSession,
            networkPolicy: networkPolicy,
            uploadOptions: uploadOptions
        ) { objectKey in
            S3CompatibleHTTP.amazonS3Target(
                bucket: bucket,
                objectKey: objectKey,
                region: region,
                parsedEndpoint: parsedEndpoint
            )
        }
    }

    public nonisolated func publicURL(for key: String) -> URL {
        core.publicURL(for: key)
    }

    public func upload(file: URL, key: String, contentType: String) async throws -> URL {
        try await core.upload(file: file, key: key, contentType: contentType)
    }

    public func delete(key: String) async throws {
        try await core.delete(key: key)
    }

    public func validateConfig() async throws {
        try await validateConfig(networkPolicy: core.networkPolicy)
    }

    public func validateConfig(networkPolicy: NetworkPolicy) async throws {
        try await validateConfig(networkPolicy: networkPolicy, session: core.session)
    }
}
