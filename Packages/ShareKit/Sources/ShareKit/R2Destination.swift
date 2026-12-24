import Foundation
import SharedKit

/// Shared upload/delete transport core for S3-compatible destinations (`R2Destination`, `S3Destination`).
struct S3CompatibleDestinationCore: Sendable {
    let config: ShareConfig
    let region: String
    let accessKey: String
    let secretKey: String
    let session: URLSession
    let networkPolicy: NetworkPolicy
    let uploadOptions: S3UploadOptions
    let targetForObjectKey: @Sendable (String) -> S3CompatibleHTTP.Target

    func publicURL(for key: String) -> URL {
        config.publicURL(forObjectKey: config.objectKey(for: key))
    }

    func upload(file: URL, key: String, contentType: String) async throws -> URL {
        let objectKey = config.objectKey(for: key)
        try await S3CompatibleHTTP.putObject(
            file: file,
            target: targetForObjectKey(objectKey),
            region: region,
            accessKeyId: accessKey,
            secretAccessKey: secretKey,
            contentType: contentType,
            session: session,
            networkPolicy: networkPolicy,
            options: uploadOptions
        )
        return config.publicURL(forObjectKey: objectKey)
    }

    func delete(key: String) async throws {
        let objectKey = config.objectKey(for: key)
        try await S3CompatibleHTTP.deleteObject(
            target: targetForObjectKey(objectKey),
            region: region,
            accessKeyId: accessKey,
            secretAccessKey: secretKey,
            session: session,
            networkPolicy: networkPolicy
        )
    }
}

public actor R2Destination: ShareDestination {
    private let core: S3CompatibleDestinationCore

    public init(
        config: ShareConfig,
        accessKey: String,
        secretKey: String,
        session: URLSession? = nil,
        networkPolicy: NetworkPolicy = .process,
        uploadOptions: S3UploadOptions = .default
    ) {
        let normalizedAccountID = S3CompatibleHTTP.normalizeAccountID(config.accountID)
        let bucket = config.bucket
        // R2 ignores region for routing; SigV4 still requires a region string.
        self.core = S3CompatibleDestinationCore(
            config: config,
            region: "auto",
            accessKey: accessKey,
            secretKey: secretKey,
            session: session ?? ShareHTTP.defaultSession,
            networkPolicy: networkPolicy,
            uploadOptions: uploadOptions
        ) { objectKey in
            S3CompatibleHTTP.r2Target(
                normalizedAccountID: normalizedAccountID,
                bucket: bucket,
                objectKey: objectKey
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
