import Foundation
import Security

// The running app, never the download or its manifest, establishes the publisher.
package enum DistributionTrust {
    package static func requirement(team: String) throws -> SecRequirement {
        guard team.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) != nil else {
            throw ReleaseUpdate.InstallError.invalid
        }
        // Apple's Developer ID intermediate and Developer ID Application leaf extensions.
        let rule = """
        identifier "\(ClioConstants.bundleIdentifier)" and anchor apple generic
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        and certificate leaf[subject.OU] = "\(team)" and notarized
        """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw ReleaseUpdate.InstallError.invalid }
        return requirement
    }

    package static func runningTeam() throws -> String {
        var process: SecCode?
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &process) == errSecSuccess, let process,
              SecCodeCopyStaticCode(process, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              SecCodeCheckValidity(process, [], try requirement(team: team)) == errSecSuccess else {
            throw ReleaseUpdate.InstallError.invalid
        }
        return team
    }

    package static func checkTeam(_ signedTeam: String?, expected: String) throws {
        guard signedTeam == expected else { throw ReleaseUpdate.InstallError.invalid }
    }

    package static func verify(_ url: URL, team: String) throws {
        var code: SecStaticCode?
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, try requirement(team: team)) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any],
              fields[kSecCodeInfoTimestamp as String] is Date,
              let bits = fields[kSecCodeInfoFlags as String] as? UInt32,
              bits & SecCodeSignatureFlags.runtime.rawValue != 0 else {
            throw ReleaseUpdate.InstallError.invalid
        }
        try checkTeam(fields[kSecCodeInfoTeamIdentifier as String] as? String, expected: team)
    }
}
