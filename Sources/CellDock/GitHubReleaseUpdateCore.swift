import CryptoKit
import Foundation
import Security

// Pure Foundation + CryptoKit + Security helpers backing the native GitHub
// Releases updater. This file intentionally avoids AppKit, SwiftUI, Sparkle,
// and L10n so the self-test binaries (U60SelfTests / CellDockSelfTests) can
// compile and unit-test it directly.

// MARK: - Semantic versions

struct CellDockSemanticVersion: Comparable, Equatable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    /// Dot-separated prerelease identifiers (empty for stable releases).
    let prerelease: [String]

    var description: String {
        var text = "\(major).\(minor).\(patch)"
        if !prerelease.isEmpty {
            text += "-" + prerelease.joined(separator: ".")
        }
        return text
    }

    /// Parses `1`...`3` dot-separated non-negative integer parts plus an
    /// optional `-prerelease` suffix, tolerating a leading `v`/`V` and a
    /// trailing `+build` suffix.
    init?(raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text = String(text.dropFirst())
        }
        // Drop the build-metadata (`+...`) suffix before anything else.
        if let plusIndex = text.firstIndex(of: "+") {
            text = String(text[text.startIndex..<plusIndex])
        }
        guard !text.isEmpty else { return nil }

        var coreText = text
        var prereleaseIdentifiers: [String] = []
        if let dashIndex = text.firstIndex(of: "-") {
            coreText = String(text[text.startIndex..<dashIndex])
            let prereleaseText = String(text[text.index(after: dashIndex)...])
            guard !prereleaseText.isEmpty else { return nil }
            prereleaseIdentifiers = prereleaseText.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard prereleaseIdentifiers.allSatisfy({ !$0.isEmpty }) else { return nil }
        }

        let coreParts = coreText.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard !coreParts.isEmpty, coreParts.count <= 3 else { return nil }
        var numbers: [Int] = []
        for part in coreParts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let value = Int(part), value >= 0 else {
                return nil
            }
            numbers.append(value)
        }
        major = numbers[0]
        minor = numbers.count > 1 ? numbers[1] : 0
        patch = numbers.count > 2 ? numbers[2] : 0
        prerelease = prereleaseIdentifiers
    }

    static func < (lhs: CellDockSemanticVersion, rhs: CellDockSemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        // A stable release always outranks a prerelease of the same core.
        if lhs.prerelease.isEmpty, rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) {
            if left == right { continue }
            let leftNumber = Int(left)
            let rightNumber = Int(right)
            if let leftNumber, let rightNumber {
                return leftNumber < rightNumber
            }
            // Numeric identifiers always have lower precedence than
            // alphanumeric identifiers.
            if leftNumber != nil { return true }
            if rightNumber != nil { return false }
            return left < right
        }
        // A larger set of prerelease fields outranks a smaller prefix.
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

// MARK: - Release manifest

struct CellDockReleaseManifest: Codable, Equatable {
    let version: String
    let build: Int
    let tag: String
    let zipAsset: String
    let dmgAsset: String?
    let zipSHA256: String
    let zipEd25519Signature: String
}

// MARK: - GitHub Releases API models

struct CellDockGitHubAsset: Codable, Equatable, Identifiable {
    let id: Int
    let name: String
    let size: Int
    let url: String
    let browserDownloadUrl: String

    enum CodingKeys: String, CodingKey {
        case id, name, size, url
        case browserDownloadUrl = "browser_download_url"
    }
}

struct CellDockGitHubRelease: Codable, Equatable, Identifiable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlUrl: String
    let prerelease: Bool
    let draft: Bool
    let publishedAt: String?
    let assets: [CellDockGitHubAsset]

    var id: String { tagName }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name, body, prerelease, draft, assets
        case htmlUrl = "html_url"
        case publishedAt = "published_at"
    }
}

// MARK: - Verification errors

enum CellDockUpdateVerificationError: Error, Equatable, LocalizedError {
    case invalidSHA256Format
    case sha256Mismatch(expected: String, actual: String)
    case invalidPublicKey
    case invalidSignatureEncoding
    case ed25519VerificationFailed

    var errorDescription: String? {
        switch self {
        case .invalidSHA256Format:
            return "The expected SHA256 digest is not 64 hexadecimal characters."
        case .sha256Mismatch(let expected, let actual):
            return "SHA256 mismatch: expected \(expected), found \(actual)."
        case .invalidPublicKey:
            return "The Ed25519 public key is missing or malformed."
        case .invalidSignatureEncoding:
            return "The Ed25519 signature is not 64 base64-decoded bytes."
        case .ed25519VerificationFailed:
            return "The Ed25519 signature does not match the downloaded file."
        }
    }
}

// MARK: - Release comparison & verification

enum CellDockReleaseComparison {
    static func isReleaseNewer(
        remoteVersion: String,
        remoteBuild: Int?,
        localVersion: String,
        localBuild: Int?
    ) -> Bool {
        let remote = CellDockSemanticVersion(raw: remoteVersion)
        let local = CellDockSemanticVersion(raw: localVersion)
        if let remote, let local {
            if remote != local { return remote > local }
            return (remoteBuild ?? 0) > (localBuild ?? 0)
        }
        // Never treat an unparseable/non-semver remote tag with a different
        // name (or empty string) as newer than the installed app; only allow
        // a higher integer build when the non-empty version strings match.
        let remoteText = remoteVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let localText = localVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remoteText.isEmpty, remoteText == localText else { return false }
        return (remoteBuild ?? 0) > (localBuild ?? 0)
    }

    /// Extracts the digest for `assetName` from `sha256sum` / `shasum -a 256`
    /// output (`<hex>  <filename>` or `<hex> *<filename>`), matching either
    /// the exact filename or its last path component.
    static func parseSHA256(forAsset assetName: String, in sumsText: String) -> String? {
        let target = URL(fileURLWithPath: assetName).lastPathComponent
        for rawLine in sumsText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let columns = line.split(
                omittingEmptySubsequences: true,
                whereSeparator: { $0 == " " || $0 == "\t" }
            )
            guard columns.count >= 2 else { continue }
            let digest = columns[0].lowercased()
            guard digest.count == 64, digest.allSatisfy(\.isHexDigit) else { continue }
            var name = String(columns[1])
            if name.hasPrefix("*") {
                name = String(name.dropFirst())
            }
            if name == assetName
                || name == target
                || URL(fileURLWithPath: name).lastPathComponent == target {
                return digest
            }
        }
        return nil
    }

    static func sha256Hex(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func verifySHA256(data: Data, expectedHex: String) throws {
        let expected = expectedHex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard expected.count == 64, expected.allSatisfy(\.isHexDigit) else {
            throw CellDockUpdateVerificationError.invalidSHA256Format
        }
        let actual = sha256Hex(for: data)
        guard actual == expected else {
            throw CellDockUpdateVerificationError.sha256Mismatch(expected: expected, actual: actual)
        }
    }

    static func verifyEd25519(data: Data, signatureBase64: String, publicKeyBase64: String) throws {
        let keyText = publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        let signatureText = signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let keyData = Data(base64Encoded: keyText), keyData.count == 32 else {
            throw CellDockUpdateVerificationError.invalidPublicKey
        }
        let publicKey: Curve25519.Signing.PublicKey
        do {
            publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        } catch {
            throw CellDockUpdateVerificationError.invalidPublicKey
        }
        guard let signature = Data(base64Encoded: signatureText), signature.count == 64 else {
            throw CellDockUpdateVerificationError.invalidSignatureEncoding
        }
        guard publicKey.isValidSignature(signature, for: data) else {
            throw CellDockUpdateVerificationError.ed25519VerificationFailed
        }
    }
}

// MARK: - Keychain storage for the GitHub PAT

enum CellDockUpdateKeychain {
    static let service = "app.celldock.mac.updater"
    static let account = "github-pat"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func loadToken() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        let token = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return token.isEmpty ? nil : token
    }

    @discardableResult
    static func saveToken(_ token: String) -> OSStatus {
        let data = Data(token.utf8)
        let existing = SecItemCopyMatching(baseQuery as CFDictionary, nil)
        if existing == errSecSuccess {
            return SecItemUpdate(
                baseQuery as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
        }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        return SecItemAdd(addQuery as CFDictionary, nil)
    }

    @discardableResult
    static func deleteToken() -> OSStatus {
        SecItemDelete(baseQuery as CFDictionary)
    }
}
