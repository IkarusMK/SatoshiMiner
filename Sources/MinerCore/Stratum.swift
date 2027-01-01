import Foundation

/// A job from the pool (mining.notify).
public struct StratumJob: Equatable, Sendable {
    let id: String
    let previousHash: Data
    let coinbase1: Data
    let coinbase2: Data
    let branches: [Data]
    let version: UInt32
    let bits: UInt32
    let time: UInt32
    let cleanJobs: Bool

    init(id: String, previousHash: Data, coinbase1: Data, coinbase2: Data, branches: [Data],
         version: UInt32, bits: UInt32, time: UInt32, cleanJobs: Bool) {
        self.id = id
        self.previousHash = previousHash
        self.coinbase1 = coinbase1
        self.coinbase2 = coinbase2
        self.branches = branches
        self.version = version
        self.bits = bits
        self.time = time
        self.cleanJobs = cleanJobs
    }

    init?(params: [Any]) {
        guard params.count >= 9,
              let id = params[0] as? String,
              let previous = (params[1] as? String).flatMap(Data.init(hex:)), previous.count == 32,
              let first = (params[2] as? String).flatMap(Data.init(hex:)),
              let second = (params[3] as? String).flatMap(Data.init(hex:)),
              let branchTexts = params[4] as? [String],
              let version = (params[5] as? String).flatMap({ UInt32($0, radix: 16) }),
              let bits = (params[6] as? String).flatMap({ UInt32($0, radix: 16) }),
              let time = (params[7] as? String).flatMap({ UInt32($0, radix: 16) }),
              let clean = params[8] as? Bool
        else { return nil }
        let branches = branchTexts.compactMap(Data.init(hex:)).filter { $0.count == 32 }
        guard branches.count == branchTexts.count else { return nil }
        self.init(id: id, previousHash: previous, coinbase1: first, coinbase2: second, branches: branches,
                  version: version, bits: bits, time: time, cleanJobs: clean)
    }

    /// The 80-byte block header with nonce 0.
    func header(extranonce1: Data, extranonce2: Data, versionBits: UInt32 = 0) -> Data {
        let coinbase = sha256d(coinbase1 + extranonce1 + extranonce2 + coinbase2)
        let root = branches.reduce(coinbase) { sha256d($0 + $1) }
        let previous = bigEndianWords(previousHash).reduce(Data()) { $0 + Self.littleEndian($1) }
        return Self.littleEndian(version ^ versionBits) + previous + root
            + Self.littleEndian(time) + Self.littleEndian(bits) + Data(count: 4)
    }

    /// Version changes that let the GPU hash several headers together. Only
    /// uses bits the pool allows and the job leaves at zero: pools disagree on
    /// whether a submitted bit replaces or flips one, here both mean the same.
    func versionRolls(mask: UInt32, count: Int) -> [UInt32] {
        let free = (0..<32).map { UInt32(1) << $0 }.filter { mask & $0 != 0 }
        let needed = (count - 1).bitWidth - (count - 1).leadingZeroBitCount
        guard version & mask == 0, free.count >= needed else { return [0] }
        return (0..<count).map { number in
            (0..<needed).reduce(0) { number >> $1 & 1 == 1 ? $0 | free[$1] : $0 }
        }
    }

    private static func littleEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}

public struct Share: Equatable, Sendable {
    let jobID: String
    let extranonce2: Data
    let time: UInt32
    let nonce: UInt32
    /// nil if the pool did not agree to version rolling.
    let versionBits: UInt32?
    /// The complete version field of the header.
    let version: UInt32
    public let difficulty: Double
    public let isBlock: Bool
}

enum StratumMessage: Equatable {
    case subscribed(id: Int, extranonce1: Data, extranonce2Size: Int)
    case job(StratumJob)
    case difficulty(Double)
    case versionMask(UInt32)
    case response(id: Int, ok: Bool, error: String?)
    case unknown

    static func parse(_ line: String) -> StratumMessage {
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return .unknown }
        if let method = json["method"] as? String {
            let params = json["params"] as? [Any] ?? []
            switch method {
            case "mining.notify":
                return StratumJob(params: params).map(StratumMessage.job) ?? .unknown
            case "mining.set_difficulty":
                guard let value = params.first as? Double, value > 0, value.isFinite else { return .unknown }
                return .difficulty(value)
            case "mining.set_version_mask":
                return (params.first as? String).flatMap { UInt32($0, radix: 16) }.map(StratumMessage.versionMask) ?? .unknown
            default:
                return .unknown
            }
        }
        guard let id = json["id"] as? Int else { return .unknown }
        if let error = json["error"], !(error is NSNull) {
            let text = (error as? [Any]).flatMap { $0.count > 1 ? $0[1] as? String : nil }
            return .response(id: id, ok: false, error: text ?? String(localized: "Pool error"))
        }
        if let result = json["result"] as? [String: Any] {
            guard result["version-rolling"] as? Bool == true,
                  let mask = (result["version-rolling.mask"] as? String).flatMap({ UInt32($0, radix: 16) })
            else { return .unknown }
            return .versionMask(mask)
        }
        if let result = json["result"] as? [Any] {
            guard result.count >= 3, let extranonce = (result[1] as? String).flatMap(Data.init(hex:)),
                  let size = result[2] as? Int, (1...8).contains(size) else { return .unknown }
            return .subscribed(id: id, extranonce1: extranonce, extranonce2Size: size)
        }
        guard let ok = json["result"] as? Bool else { return .unknown }
        return .response(id: id, ok: ok, error: ok ? nil : String(localized: "rejected"))
    }
}

enum StratumRequest {
    static func line(id: Int, method: String, params: [Any]) -> Data {
        let body = try? JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        return (body ?? Data()) + Data([0x0a])
    }

    static func submit(id: Int, user: String, share: Share) -> Data {
        line(id: id, method: "mining.submit", params: [
            user, share.jobID, share.extranonce2.hex,
            String(format: "%08x", share.time), String(format: "%08x", share.nonce),
        ] + (share.versionBits.map { [String(format: "%08x", $0)] } ?? []))
    }
}

/// Joins the pieces that arrive from the network into lines.
struct LineBuffer {
    let limit: Int
    private var rest = Data()

    init(limit: Int) { self.limit = limit }

    mutating func append(_ data: Data) throws -> [String] {
        var parts = (rest + data).split(separator: 0x0a, omittingEmptySubsequences: false)
        rest = Data(parts.removeLast())
        guard rest.count <= limit else { throw MinerError.lineTooLong }
        return parts.filter { !$0.isEmpty }.map { String(decoding: $0, as: UTF8.self) }
    }
}
