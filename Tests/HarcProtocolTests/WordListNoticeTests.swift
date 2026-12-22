import CryptoKit
import Foundation
import Testing
@testable import HarcProtocol

@Test("The bundled SAS word list has its BIP 39 acknowledgment alongside it")
func bundledWordListNotice() throws {
    let words = try #require(Bundle.module.url(forResource: "harc-sas-words-v1", withExtension: "txt"))
    let notice = try #require(Bundle.module.url(forResource: "harc-sas-words-v1-notice", withExtension: "txt"))
    #expect(notice.deletingLastPathComponent() == words.deletingLastPathComponent())

    let text = try String(contentsOf: notice, encoding: .utf8)
    #expect(text.contains(words.lastPathComponent))
    #expect(text.contains("bitcoin/bips/") && text.contains("bip-0039/english.txt"))
    #expect(text.contains("Marek Palatinus, Pavol Rusnak, Aaron Voisine, Sean Bowe"))
    #expect(text.contains("This BIP falls under the MIT License."))
    #expect(text.contains("trezor/python-mnemonic/"))

    // Pin the complete reference project's LICENSE, including its copyright and disclaimer.
    let start = try #require(text.range(of: "The MIT License (MIT)")?.lowerBound)
    let digest = SHA256.hash(data: Data(text[start...].utf8))
        .map { String(format: "%02x", $0) }.joined()
    #expect(digest == "d5e3c7c62a84e80073201e2f6e5130e9e6804fa05f8ac4f8b26a13c7d3969697")
}
