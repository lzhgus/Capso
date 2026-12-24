import CapsoTestSupport
import Foundation
import Testing
@testable import SharedKit

@Suite("NetworkPolicy")
struct NetworkPolicyTests {
    @Test("Offline mode defaults to false when unset")
    func defaultsToFalse() throws {
        try withIsolatedUserDefaults(prefix: "test.networkPolicy.default") { defaults in
            let policy = NetworkPolicy(defaults: defaults)
            let settings = AppSettings(defaults: defaults)

            #expect(!policy.isOffline)
            #expect(!policy.isManaged)
            #expect(!settings.offlineMode)
            #expect(!settings.isOfflineModeManaged)
        }
    }

    @Test("AppSettings.offlineMode persists under OfflineMode key")
    func persistsUnderOfflineModeKey() throws {
        try withIsolatedUserDefaults(prefix: "test.networkPolicy.persist") { defaults in
            let settings = AppSettings(defaults: defaults)
            settings.offlineMode = true

            #expect(defaults.bool(forKey: "OfflineMode"))
            #expect(defaults.bool(forKey: NetworkPolicy.defaultsKey))
            #expect(AppSettings(defaults: defaults).offlineMode)
            #expect(NetworkPolicy(defaults: defaults).isOffline)

            settings.offlineMode = false
            #expect(!defaults.bool(forKey: "OfflineMode"))
            #expect(!AppSettings(defaults: defaults).offlineMode)
            #expect(!NetworkPolicy(defaults: defaults).isOffline)
        }
    }

    @Test("NetworkPolicy(defaults:) evaluates OfflineMode directly from defaults")
    func evaluatesDefaults() throws {
        try withIsolatedUserDefaults(prefix: "test.networkPolicy.evaluate") { defaults in
            defaults.set(true, forKey: NetworkPolicy.defaultsKey)

            let policy = NetworkPolicy(defaults: defaults)
            #expect(policy == NetworkPolicy(isOffline: true, isManaged: false))

            defaults.set(false, forKey: NetworkPolicy.defaultsKey)
            #expect(NetworkPolicy(defaults: defaults) == NetworkPolicy(isOffline: false, isManaged: false))
        }
    }

    @Test("Explicit initializer preserves isOffline and isManaged flags")
    func explicitInit() {
        let managed = NetworkPolicy(isOffline: true, isManaged: true)
        #expect(managed.isOffline)
        #expect(managed.isManaged)

        let defaultManaged = NetworkPolicy(isOffline: true)
        #expect(defaultManaged.isOffline)
        #expect(!defaultManaged.isManaged)
    }
}
