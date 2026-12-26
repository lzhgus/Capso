import Darwin
import Foundation
import Security

enum PeerIdentity {
    private static let flags = SecCSFlags()

    /// Resolve the connected process through the kernel's audit token. A PID
    /// alone can be recycled while an access prompt is open.
    static func verify(_ fd: Int32) throws -> pid_t {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        var uid = uid_t(), gid = gid_t()
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token) else { throw AgentFailure.denied }
        let data = withUnsafeBytes(of: token) { Data($0) }
        var peer: SecCode?
        var own: SecCode?
        var ownStatic: SecStaticCode?
        var requirement: SecRequirement?
        var pid: pid_t = 0
        length = socklen_t(MemoryLayout.size(ofValue: pid))
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary,
                                             flags, &peer) == errSecSuccess, let peer,
              SecCodeCopySelf(flags, &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, flags, &ownStatic) == errSecSuccess, let ownStatic,
              SecCodeCopyDesignatedRequirement(ownStatic, flags, &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(peer, flags, requirement) == errSecSuccess,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 1 else { throw AgentFailure.denied }
        return pid
    }

    private static func info(_ pid: pid_t) throws -> proc_bsdinfo {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == geteuid(), info.pbi_status != SZOMB else { throw AgentFailure.parentExited }
        return info
    }

    static func hasParent(_ identity: AgentIdentity, bridge: pid_t) -> Bool {
        guard let child = try? info(bridge), child.pbi_ppid == identity.parentPID,
              let parent = try? info(identity.parentPID) else { return false }
        return parent.pbi_start_tvsec * 1_000_000 + parent.pbi_start_tvusec == identity.started
    }

    static func parent(of bridge: pid_t) throws -> AgentIdentity {
        let pid = try pid_t(info(bridge).pbi_ppid)
        let parent = try info(pid)
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { throw AgentFailure.parentExited }
        let executable = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)).lastPathComponent
        let signer = signer(of: pid)
        guard try info(bridge).pbi_ppid == pid else { throw AgentFailure.parentExited }
        return AgentIdentity(executable: executable, signer: signer, parentPID: pid,
                             started: parent.pbi_start_tvsec * 1_000_000 + parent.pbi_start_tvusec)
    }

    private static func signer(of pid: pid_t) -> Signer? {
        var code: SecCode?
        var requirement: SecRequirement?
        var staticCode: SecStaticCode?
        var details: CFDictionary?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary,
                                             flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("anchor apple generic" as CFString, flags, &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, flags, requirement) == errSecSuccess,
              SecCodeCopyStaticCode(code, flags, &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &details) == errSecSuccess,
              let fields = details as? [String: Any],
              let team = fields[kSecCodeInfoTeamIdentifier as String] as? String,
              let identifier = fields[kSecCodeInfoIdentifier as String] as? String else { return nil }
        let chain = fields[kSecCodeInfoCertificates as String] as? [SecCertificate]
        var commonName: CFString?
        if let leaf = chain?.first, SecCertificateCopyCommonName(leaf, &commonName) == errSecSuccess,
           let commonName {
            return Signer(team: team, identifier: identifier,
                          developerName: developerName(from: commonName as String, team: team,
                                                       developerID: isDeveloperID(code)))
        }
        return Signer(team: team, identifier: identifier)
    }

    static let developerIDRequirement = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    private static func isDeveloperID(_ code: SecCode) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(developerIDRequirement as CFString, flags, &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    static func developerName(from commonName: String, team: String, developerID: Bool) -> String? {
        let prefix = "Developer ID Application: "
        guard developerID, commonName.hasPrefix(prefix) else { return nil }
        var name = String(commonName.dropFirst(prefix.count))
        let suffix = " (\(team))"
        if name.hasSuffix(suffix) { name.removeLast(suffix.count) }
        name = ApprovalCenter.cleanLabel(name)
        return name.isEmpty ? nil : name
    }
}
