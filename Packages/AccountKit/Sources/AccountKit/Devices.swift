import CryptoKit
import Foundation
import IOKit
import Security

extension AccountKeychain {
    func installationID() throws -> UUID {
        let account = "installation"
        return try Installation.identifier(read: { try helper.get(account: account) }) { id in
            // Add only. Two processes creating the first item must converge on the winner.
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: helper.service,
                kSecAttrAccount as String: account,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                kSecAttrSynchronizable as String: false,
                kSecValueData as String: Data(id.uuidString.utf8)
            ]
            return SecItemAdd(query as CFDictionary, nil)
        }
    }
}

enum Installation {
    static func identifier(read: () throws -> String?, insert: (UUID) -> OSStatus) throws -> UUID {
        // KeychainHelper returns nil only for errSecItemNotFound.
        if let existing = try read() {
            guard let id = UUID(uuidString: existing) else { throw CloudAccount.Issue.storage }
            return id
        }
        let id = UUID()
        switch insert(id) {
        case errSecSuccess: return id
        case errSecDuplicateItem:
            if let value = try read(), let winner = UUID(uuidString: value) { return winner }
        default: break
        }
        throw CloudAccount.Issue.storage
    }

    // Keep the Keychain seed local. Encode the account-specific MAC as a version 8 UUID.
    static func scopedID(seed: UUID, email: String) -> UUID {
        let key = SymmetricKey(data: Data(seed.uuidString.lowercased().utf8))
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mac = HMAC<SHA256>.authenticationCode(for: Data(address.utf8), using: key)
        var bytes = mac.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
        bytes.6 = (bytes.6 & 0x0f) | 0x80
        bytes.8 = (bytes.8 & 0x3f) | 0x80
        return UUID(uuid: bytes)
    }

    static func family(_ product: String) -> String {
        for name in ["MacBook Pro", "MacBook Air", "MacBook", "Mac mini", "Mac Studio", "Mac Pro", "iMac"] {
            if product.hasPrefix(name) || product.hasPrefix(name.replacingOccurrences(of: " ", with: "")) {
                return name
            }
        }
        return "Mac"
    }

    static var name: String {
        // Only ever transmit a known family label, never a host name or raw identifier.
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        if entry != 0 {
            defer { IOObjectRelease(entry) }
            if let data = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, nil, 0)?
                .takeRetainedValue() as? Data {
                let label = family(String(decoding: data, as: UTF8.self))
                if label != "Mac" { return label }
            }
        }
        var bytes = [CChar](repeating: 0, count: 128)
        var size = bytes.count
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return "Mac" }
        return bytes.withUnsafeBufferPointer { family(String(cString: $0.baseAddress!)) }
    }
}

public struct CloudDevice: Identifiable, Hashable, Decodable, Sendable {
    public let id, version: UUID
    public let name: String
    public let addedAt, lastUsed: Date
    public let current: Bool

    public static func cleanName(_ input: String) -> String {
        let scalars = input.unicodeScalars.filter {
            ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct DeviceList: Decodable, Hashable, Sendable {
    public let deviceLimit: Int
    public let devices: [CloudDevice]
    public var full: Bool { devices.count >= deviceLimit }
    public var suggested: CloudDevice? { full ? devices.last : nil }
    let challenge: String?
}

struct DeviceChoice: Error {
    let list: DeviceList
}

enum DeviceChange: Sendable {
    case list, rename(CloudDevice, String), remove(CloudDevice)
}

extension CloudClient {
    func devices(_ change: DeviceChange, token: String) async throws -> DeviceList {
        var url = config.server.appending(path: "devices")
        let event: Endpoint
        var body: [String: String]?
        switch change {
        case .list: event = .devices
        case .rename(let device, let name):
            let label = CloudDevice.cleanName(name)
            guard (1...64).contains(label.unicodeScalars.count) else { throw CloudAccount.Issue.unavailable }
            event = .renameDevice
            url.append(path: device.id.uuidString)
            body = ["version": device.version.uuidString, "name": label]
        case .remove(let device):
            guard !device.current else { throw CloudAccount.Issue.unavailable }
            event = .removeDevice
            url.append(path: device.id.uuidString)
            url.append(queryItems: [.init(name: "version", value: device.version.uuidString)])
        }
        let (data, status) = try await http.request(event, url: url, body: body, token: token)
        if status == 401 { throw Unauthorized() }
        if status == 409 { throw CloudAccount.Issue.selectionChanged }
        guard status == 200 else { throw CloudAccount.Issue.unavailable }
        return try decode(data)
    }
}

extension AuthClient {
    func replace(_ device: CloudDevice?, challenge: String, token: String) async throws -> DeviceList? {
        var body = ["challenge": challenge]
        if let device {
            body["id"] = device.id.uuidString
            body["version"] = device.version.uuidString
        }
        let (_, status) = try await http.request(.replaceDevice, url: config.server.appending(path: "devices/replace"),
                                                 body: body, token: token)
        if status == 200 { return nil }
        guard status == 409 else { throw CloudAccount.Issue.unavailable }
        let (data, result) = try await http.request(.reselectDevices, url: config.server.appending(path: "devices/reselect"),
                                                    body: [:], token: token)
        guard result == 200 else { throw CloudAccount.Issue.unavailable }
        let list: DeviceList = try decode(data)
        guard list.challenge != nil else { throw CloudAccount.Issue.unavailable }
        return list
    }
}
