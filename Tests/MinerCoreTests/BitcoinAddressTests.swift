import XCTest
@testable import MinerCore

final class BitcoinAddressTests: XCTestCase {
    /// From BIP 173, BIP 350 and the first block.
    func testKnownAddresses() {
        let known = [
            "BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KV8F3T4": "0014751e76e8199196d454941c45d1b3a323f1433bd6",
            "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0":
                "512079be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
            "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa": "76a91462e907b15cbf27d5425399ebf6f0fb50ebb88f1888ac",
            "3P14159f73E4gFr7JterCCQh9QjiTjiZrG": "a914e9c3dd0c07aac76179ebc76a6c78d4d67c6c160a87",
        ]
        for (text, script) in known {
            XCTAssertEqual(BitcoinAddress(text)?.script.hex, script, text)
            XCTAssertEqual(BitcoinAddress(text)?.isMainnet, true)
        }
        XCTAssertEqual(BitcoinAddress("tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx")?.isMainnet, false)
    }

    func testEveryTypingErrorIsNoticed() {
        for address in ["bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4", "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"] {
            for position in address.indices {
                for letter in "q2zA" where address[position] != letter {
                    let wrong = address.replacingCharacters(in: position...position, with: String(letter))
                    XCTAssertNil(BitcoinAddress(wrong), wrong)
                }
            }
        }
    }

    /// Invalid examples from BIP 173 and BIP 350, and garbage.
    func testRefusesInvalidAddresses() {
        for text in ["", "1", "bc1", "bc1q", "BC1QR508D6QEJXTDG4Y5R3ZARVARYV98GJ9P", "bc1zw508d6qejxtdg4y5r3zarvaryvqyzf3du",
                     "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqh2y7hd", "bc1gmk9yu",
                     "bc1Qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4", "bc1é", String(repeating: "1", count: 500)] {
            XCTAssertNil(BitcoinAddress(text), text)
        }
    }

    func testRewardShare() throws {
        let script = Data([0x51]), other = Data([0x52])
        func coinbase(_ outputs: [(UInt64, Data)]) -> Data {
            var data = Data([2, 0, 0, 0, 1]) + Data(count: 36) + Data([2, 9, 9]) + Data(count: 4)
            data.append(UInt8(outputs.count))
            for (value, script) in outputs {
                data.appendLittleEndian(value)
                data.append(UInt8(script.count))
                data.append(script)
            }
            return data + Data(count: 4)
        }
        XCTAssertEqual(try Coinbase.share(of: script, in: coinbase([(100, script), (0, other)])), 1)
        XCTAssertEqual(try Coinbase.share(of: script, in: coinbase([(75, script), (25, other)])), 0.75)
        XCTAssertEqual(try Coinbase.share(of: script, in: coinbase([(100, other)])), 0)
        XCTAssertThrowsError(try Coinbase.share(of: script, in: coinbase([(100, script)]).prefix(50)))
    }
}
