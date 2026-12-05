import Foundation
import Security

/// Code signature checks against the signer pinned in the registry.
public enum CodeSignature {
    /// Ids become part of a code requirement, so they are limited to reverse-DNS characters.
    public static func isValidIdentifier(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 155, id.contains("."), !id.hasPrefix("."), !id.hasSuffix(".") else { return false }
        return id.unicodeScalars.allSatisfy {
            ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) || $0 == "." || $0 == "-"
        }
    }

    /// True when `text` compiles as a code requirement by itself.
    public static func isValidRequirement(_ text: String) -> Bool {
        var requirement: SecRequirement?
        return SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess && requirement != nil
    }

    /// `identifier "<id>" and (<signer>)`. The signer must compile by itself first, so it
    /// cannot break out of the parentheses.
    public static func requirement(id: String, signer: String) throws -> SecRequirement {
        guard isValidIdentifier(id) else { throw HubError.signatureInvalid("\"\(id)\" is not a valid app id") }
        guard isValidRequirement(signer) else { throw HubError.signatureInvalid("the registry's signer is not a valid code requirement") }
        var requirement: SecRequirement?
        let text = "identifier \"\(id)\" and (\(signer))"
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            throw HubError.signatureInvalid("could not build the code requirement")
        }
        return requirement
    }

    /// Full check before installing: the signature is intact (all architectures, nested code,
    /// strict) and satisfies the app id plus the registry's signer.
    public static func verify(bundle: URL, id: String, signer: String) throws {
        try check(bundle: bundle, id: id, signer: signer,
                  flags: SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode))
    }

    /// Whether an existing copy is signed by the registry's signer. Used to decide if installing
    /// over it needs a privacy reset.
    public static func satisfies(bundle: URL, id: String, signer: String) -> Bool {
        (try? check(bundle: bundle, id: id, signer: signer, flags: SecCSFlags(rawValue: kSecCSCheckAllArchitectures))) != nil
    }

    private static func check(bundle: URL, id: String, signer: String, flags: SecCSFlags) throws {
        let requirement = try requirement(id: id, signer: signer)
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else {
            throw HubError.signatureInvalid("not a signed bundle")
        }
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error)
        guard status == errSecSuccess else {
            let detail = error?.takeRetainedValue().localizedDescription
                ?? (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
            if status == errSecCSReqFailed {
                throw HubError.signatureInvalid("it is not signed by the signer the registry names")
            }
            throw HubError.signatureInvalid(detail)
        }
    }
}

/// The facts Hub reads from a bundle's Info.plist.
public struct BundleInfo: Sendable, Equatable {
    public var identifier: String
    public var version: String

    public init?(bundle: URL) {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = dict["CFBundleIdentifier"] as? String else { return nil }
        self.identifier = identifier
        self.version = (dict["CFBundleShortVersionString"] as? String) ?? (dict["CFBundleVersion"] as? String) ?? "0"
    }
}
