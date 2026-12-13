#!/usr/bin/env swift

import Darwin
import Foundation
import Security

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 else {
    fail("usage: harc_keychain_store.swift SERVICE ACCOUNT")
}

let service = CommandLine.arguments[1]
let account = CommandLine.arguments[2]
let secret = FileHandle.standardInput.readDataToEndOfFile()
guard !secret.isEmpty else {
    fail("refusing to store an empty Keychain value")
}

let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: account,
]
let attributes: [String: Any] = [
    kSecValueData as String: secret,
    kSecAttrLabel as String: "Harc App Store Connect API (\(account))",
]

var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
if status == errSecItemNotFound {
    var item = query
    attributes.forEach { item[$0.key] = $0.value }
    status = SecItemAdd(item as CFDictionary, nil)
}

guard status == errSecSuccess else {
    let detail = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
    fail("could not save the App Store Connect key in the login Keychain: \(detail)")
}
