#!/usr/bin/env swift
// Ed25519 signing helper for CellDock release artifacts.
//
// Sign (prints one base64 signature line on stdout):
//   CELLDOCK_UPDATE_ED25519_KEY=<base64-32-byte-raw-key> \
//     xcrun swift scripts/sign_ed25519.swift <file-path>
//
// Verify (exit code 0 = valid):
//   xcrun swift scripts/sign_ed25519.swift --verify \
//     <public-key-b64> <signature-b64> <file-path>
//
// On CLT-only macOS, forward SDKROOT flags, e.g.
//   SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk \
//     xcrun swift scripts/sign_ed25519.swift <file-path>

import CryptoKit
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("sign_ed25519: \(message)\n".utf8))
    exit(1)
}

func stripWhitespace(_ text: String) -> String {
    text.components(separatedBy: .whitespacesAndNewlines).joined()
}

func readData(from path: String) -> Data {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        fail("cannot read file: \(path)")
    }
    return data
}

if arguments.first == "--verify" {
    guard arguments.count == 4 else {
        fail("usage: sign_ed25519.swift --verify <public-key-b64> <signature-b64> <file-path>")
    }
    let publicKeyData = Data(base64Encoded: stripWhitespace(arguments[1]))
    guard let publicKeyData, publicKeyData.count == 32 else {
        fail("public key must be base64 of a 32-byte raw Ed25519 public key")
    }
    let publicKey: Curve25519.Signing.PublicKey
    do {
        publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
    } catch {
        fail("invalid public key: \(error.localizedDescription)")
    }
    guard let signature = Data(base64Encoded: stripWhitespace(arguments[2])),
          signature.count == 64 else {
        fail("signature must be base64 of 64 bytes")
    }
    let data = readData(from: arguments[3])
    guard publicKey.isValidSignature(signature, for: data) else {
        fail("signature does not match the file")
    }
    exit(0)
}

guard arguments.count == 1 else {
    fail("usage: sign_ed25519.swift <file-path> | --verify <public-key-b64> <signature-b64> <file-path>")
}
guard let keyText = ProcessInfo.processInfo.environment["CELLDOCK_UPDATE_ED25519_KEY"],
      !stripWhitespace(keyText).isEmpty else {
    fail("CELLDOCK_UPDATE_ED25519_KEY is not set")
}
guard let keyData = Data(base64Encoded: stripWhitespace(keyText)), keyData.count == 32 else {
    fail("CELLDOCK_UPDATE_ED25519_KEY must be base64 of a 32-byte raw Ed25519 private key")
}
let privateKey: Curve25519.Signing.PrivateKey
do {
    privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
} catch {
    fail("invalid private key: \(error.localizedDescription)")
}
let data = readData(from: arguments[0])
let signature: Data
do {
    signature = try privateKey.signature(for: data)
} catch {
    fail("signing failed: \(error.localizedDescription)")
}
print(signature.base64EncodedString())
