import Foundation
import Security

/// Decides what may replace DeskLink. Nothing else in a download is believed: neither where
/// it came from, nor its name, nor what the other Mac says about it.
enum UpdatePackage {
    /// The project's own certificate, also in Tools/package.sh and SECURITY.md.
    static let project = "identifier \"com.desklink.app\" and certificate leaf = H\"d95638e01a413cecd2fab6b61c2d9ee62ac534e0\""

    /// The app inside the ZIP, in `folder`. `ditto` keeps everything inside that folder.
    static func unpack(_ package: URL, in folder: URL) throws -> URL {
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", package.path, folder.path]
        ditto.standardError = FileHandle.nullDevice
        do { try ditto.run() } catch { throw UpdateProblem.notInstalled }
        ditto.waitUntilExit()
        let found = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        // Also what happens when the disk is full.
        guard ditto.terminationStatus == 0 else { throw UpdateProblem.notInstalled }
        guard found == ["DeskLink.app"] else { throw UpdateProblem.damaged }
        return folder.appendingPathComponent("DeskLink.app", isDirectory: true)
    }

    /// The version of an app whose every file is covered by the expected signature.
    @discardableResult
    static func check(_ app: URL, signedBy requirement: String = project) throws -> AppVersion {
        var code: SecStaticCode?, expected: SecRequirement?, information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &expected) == errSecSuccess, let expected,
              SecStaticCodeCheckValidity(code, flags, expected) == errSecSuccess,
              SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
              // The signed copy of Info.plist, not whatever is in the folder by now.
              let plist = (information as? [String: Any])?[kSecCodeInfoPList as String] as? [String: Any],
              let version = (plist["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init)
        else { throw UpdateProblem.damaged }
        let minimum = (plist["LSMinimumSystemVersion"] as? String ?? "0").split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
            majorVersion: minimum[0], minorVersion: minimum[1], patchVersion: minimum[2])) else { throw UpdateProblem.needsNewerSystem }
        return version
    }

    /// Whether a running process is DeskLink. The kernel writes the token on each message,
    /// and it stops being valid if that process becomes another program.
    static func isGenuine(_ sender: audit_token_t, signedBy requirement: String = project) -> Bool {
        var sender = sender
        return isGenuine([kSecGuestAttributeAudit: Data(bytes: &sender, count: MemoryLayout<audit_token_t>.size)], requirement)
    }

    /// Only for a child which has not been waited for: until then, no other process can
    /// have its number.
    static func isGenuine(child: pid_t, signedBy requirement: String = project) -> Bool {
        isGenuine([kSecGuestAttributePid: child], requirement)
    }

    private static func isGenuine(_ process: [CFString: Any], _ requirement: String) -> Bool {
        var code: SecCode?, expected: SecRequirement?
        return SecCodeCopyGuestWithAttributes(nil, process as CFDictionary, [], &code) == errSecSuccess
            && SecRequirementCreateWithString(requirement as CFString, [], &expected) == errSecSuccess
            && code.map { SecCodeCheckValidity($0, [], expected) == errSecSuccess } == true
    }
}
