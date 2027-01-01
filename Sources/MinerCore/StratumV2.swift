import Foundation

/// A job on an extended channel (NewExtendedMiningJob).
struct V2Job: Equatable {
    let id: UInt32
    /// nil: only valid once SetNewPrevHash names it.
    let startTime: UInt32?
    let version: UInt32
    let isVersionRollingAllowed: Bool
    let branches: [Data]
    let coinbase1: Data
    let coinbase2: Data
}

struct V2PreviousHash: Equatable {
    let jobID: UInt32
    let hash: Data
    let startTime: UInt32
    let bits: UInt32
}

struct V2Channel: Equatable {
    let id: UInt32
    let groupID: UInt32
    let target: Data
    let extranoncePrefix: Data
    let extranonceSize: Int
}

/// Messages from the pool (specification, chapters 3.6 and 5.3).
enum V2Message: Equatable {
    /// Coinbase and merkle path together always fit in here.
    static let maximumSize = 200_000
    private static let maximumExtranonce = 32

    case connected(flags: UInt32)
    case refused(String)
    case channelOpened(V2Channel)
    case job(channel: UInt32, V2Job)
    case previousHash(channel: UInt32, V2PreviousHash)
    case target(channel: UInt32, Data)
    case extranoncePrefix(channel: UInt32, Data)
    case sharesAccepted(channel: UInt32, upTo: UInt32)
    case shareRejected(channel: UInt32, number: UInt32, String)
    case closed(channel: UInt32, String)
    case reconnect
    case other

    static func parse(type: UInt8, _ payload: Data) throws -> V2Message {
        var reader = ByteReader(payload)
        switch type {
        case 0x01:
            _ = try reader.integer(UInt16.self)
            return .connected(flags: try reader.integer(UInt32.self))
        case 0x02, 0x12:
            _ = try reader.integer(UInt32.self)
            return .refused(try reader.text())
        case 0x04:
            return .reconnect
        case 0x14:
            _ = try reader.integer(UInt32.self)
            let id = try reader.integer(UInt32.self)
            let target = try reader.bytes(32)
            let size = Int(try reader.integer(UInt16.self))
            let prefix = try reader.prefixed(UInt8.self)
            guard size + prefix.count <= 2 * maximumExtranonce else { throw ByteError.tooShort }
            return .channelOpened(V2Channel(id: id, groupID: try reader.integer(UInt32.self), target: target,
                                            extranoncePrefix: prefix, extranonceSize: size))
        case 0x18:
            return .closed(channel: try reader.integer(UInt32.self), try reader.text())
        case 0x19:
            return .extranoncePrefix(channel: try reader.integer(UInt32.self), try reader.prefixed(UInt8.self))
        case 0x1c:
            return .sharesAccepted(channel: try reader.integer(UInt32.self), upTo: try reader.integer(UInt32.self))
        case 0x1d:
            return .shareRejected(channel: try reader.integer(UInt32.self),
                                  number: try reader.integer(UInt32.self), try reader.text())
        case 0x1f:
            return .job(channel: try reader.integer(UInt32.self), try job(&reader))
        case 0x20:
            return .previousHash(channel: try reader.integer(UInt32.self), V2PreviousHash(
                jobID: try reader.integer(UInt32.self), hash: try reader.bytes(32),
                startTime: try reader.integer(UInt32.self), bits: try reader.integer(UInt32.self)))
        case 0x21:
            return .target(channel: try reader.integer(UInt32.self), try reader.bytes(32))
        default:
            return .other
        }
    }

    private static func job(_ reader: inout ByteReader) throws -> V2Job {
        let id = try reader.integer(UInt32.self)
        let hasTime = try reader.integer(UInt8.self) != 0
        return V2Job(id: id, startTime: hasTime ? try reader.integer(UInt32.self) : nil,
                     version: try reader.integer(UInt32.self),
                     isVersionRollingAllowed: try reader.integer(UInt8.self) & 1 == 1,
                     branches: try (0..<(try reader.integer(UInt8.self))).map { _ in try reader.bytes(32) },
                     coinbase1: try reader.prefixed(UInt16.self), coinbase2: try reader.prefixed(UInt16.self))
    }
}

private extension ByteReader {
    mutating func text() throws -> String { String(decoding: try prefixed(UInt8.self), as: UTF8.self) }
}

/// Messages to the pool, as complete frames.
enum V2Request {
    static let headerSize = 6
    private static let channelFlag: UInt16 = 0x8000
    private static let protocolVersion: UInt16 = 2

    static func setupConnection(host: String, port: UInt16, vendor: String) -> Data {
        var body = Data([0])
        body.appendLittleEndian(protocolVersion)
        body.appendLittleEndian(protocolVersion)
        body.appendLittleEndian(UInt32(0))
        body.appendShortText(host)
        body.appendLittleEndian(port)
        [vendor, "Mac", vendor, ""].forEach { body.appendShortText($0) }
        return frame(type: 0x00, body)
    }

    static func openChannel(user: String, hashRate: Double, minimumExtranonce: UInt16) -> Data {
        var body = Data()
        body.appendLittleEndian(UInt32(1))
        body.appendShortText(user)
        body.appendLittleEndian(Float(hashRate).bitPattern)
        body.append(Data(repeating: 0xff, count: 32))
        body.appendLittleEndian(minimumExtranonce)
        return frame(type: 0x13, body)
    }

    static func submit(channel: UInt32, number: UInt32, job: UInt32, share: Share) -> Data {
        var body = Data()
        [channel, number, job, share.nonce, share.time, share.version].forEach { body.appendLittleEndian($0) }
        body.append(UInt8(share.extranonce2.count))
        body.append(share.extranonce2)
        return frame(type: 0x1b, isForChannel: true, body)
    }

    private static func frame(type: UInt8, isForChannel: Bool = false, _ body: Data) -> Data {
        var frame = Data()
        frame.appendLittleEndian(isForChannel ? channelFlag : 0)
        frame.append(type)
        frame.appendLittleEndian(UInt32(body.count))
        return frame.dropLast() + body
    }
}

/// Encrypts frames and puts them back together (specification, 4.6).
struct V2Line {
    private static let maximumBlock = 65_535 - NoiseCipher.tagSize
    private static let sealedHeader = V2Request.headerSize + NoiseCipher.tagSize

    private var sending: NoiseCipher
    private var receiving: NoiseCipher
    private var buffer = Data()
    private var pending: (type: UInt8, size: Int)?

    init(sending: NoiseCipher, receiving: NoiseCipher) {
        self.sending = sending
        self.receiving = receiving
    }

    mutating func seal(_ frame: Data) throws -> Data {
        let header = try sending.seal(Data(frame.prefix(V2Request.headerSize)))
        return try header + sending.seal(Data(frame.dropFirst(V2Request.headerSize)))
    }

    mutating func append(_ data: Data) { buffer.append(data) }

    /// The next complete message, or nil until more data arrives.
    mutating func next() throws -> (type: UInt8, payload: Data)? {
        if pending == nil {
            guard buffer.count >= Self.sealedHeader else { return nil }
            var reader = ByteReader(try receiving.open(take(Self.sealedHeader)))
            _ = try reader.integer(UInt16.self)
            let type = try reader.integer(UInt8.self)
            let size = try reader.bytes(3).reversed().reduce(0) { $0 << 8 | Int($1) }
            guard size <= V2Message.maximumSize else { throw MinerError.lineTooLong }
            pending = (type, size)
        }
        guard let (type, size) = pending else { return nil }
        let blocks = (size + Self.maximumBlock - 1) / Self.maximumBlock
        guard buffer.count >= size + blocks * NoiseCipher.tagSize else { return nil }
        pending = nil
        var payload = Data()
        while payload.count < size {
            let length = min(Self.maximumBlock, size - payload.count)
            payload += try receiving.open(take(length + NoiseCipher.tagSize))
        }
        return (type, payload)
    }

    private mutating func take(_ count: Int) -> Data {
        defer { buffer = Data(buffer.dropFirst(count)) }
        return Data(buffer.prefix(count))
    }
}

/// What the pool has sent so far, and which work follows from it.
struct V2WorkState {
    /// A pool keeps a few jobs ready at most. More would only fill the memory.
    private static let maximumFutureJobs = 32
    private static let versionBits: UInt32 = 0x1fffe000

    private var channel: V2Channel?
    private var target = Data()
    private var extranoncePrefix = Data()
    private var futureJobs: [V2Job] = []
    private var previous: V2PreviousHash?
    private(set) var active: (job: StratumJob, difficulty: Double, prefix: Data, mask: UInt32)?

    var channelID: UInt32? { channel?.id }

    func work(session: Int) -> Work? {
        guard let channel, let active else { return nil }
        return Work(job: active.job, extranonce1: active.prefix, extranonce2Size: channel.extranonceSize,
                    difficulty: active.difficulty, versionMask: active.mask, session: session)
    }

    /// How much of the block reward the current job pays to `script`.
    func rewardShare(of script: Data) throws -> Double {
        guard let channel, let active else { return 0 }
        return try Coinbase.share(of: script, in: active.job.coinbase1 + active.prefix
            + Data(count: channel.extranonceSize) + active.job.coinbase2)
    }

    private func isForUs(_ id: UInt32) -> Bool { id == channel?.id || id == channel?.groupID }

    /// Returns true if there is new work.
    mutating func apply(_ message: V2Message) -> Bool {
        switch message {
        case .channelOpened(let new) where channel == nil:
            channel = new
            target = new.target
            extranoncePrefix = new.extranoncePrefix
        case .target(let id, let new) where isForUs(id):
            // Counts for the next job. The one being worked on keeps its target.
            target = new
        case .extranoncePrefix(let id, let new) where id == channel?.id:
            extranoncePrefix = new
        case .job(let id, let job) where isForUs(id):
            guard let time = job.startTime else {
                futureJobs = (futureJobs.filter { $0.id != job.id } + [job]).suffix(Self.maximumFutureJobs)
                return false
            }
            guard let previous else { return false }
            return activate(job, time: time, previous)
        case .previousHash(let id, let new) where isForUs(id):
            previous = new
            let job = futureJobs.first { $0.id == new.jobID }
            futureJobs = []
            // Anything older is worthless now, even if the new job is missing.
            active = nil
            guard let job else { return true }
            return activate(job, time: new.startTime, new)
        default:
            break
        }
        return false
    }

    private mutating func activate(_ job: V2Job, time: UInt32, _ previous: V2PreviousHash) -> Bool {
        // A hair harder than the target, so rounding never produces a bad share.
        let difficulty = difficulty(ofHash: target) * (1 + 1e-12)
        active = (StratumJob(job, previousHash: previous.hash, bits: previous.bits, time: time), difficulty,
                  extranoncePrefix, job.isVersionRollingAllowed ? Self.versionBits & ~job.version : 0)
        return true
    }
}

private extension StratumJob {
    init(_ job: V2Job, previousHash: Data, bits: UInt32, time: UInt32) {
        // V1 swaps the bytes of every word; `header` swaps them back.
        let swapped = stride(from: 0, to: previousHash.count, by: 4).reduce(Data()) {
            $0 + previousHash[$1..<($1 + 4)].reversed()
        }
        self.init(id: String(job.id), previousHash: swapped, coinbase1: job.coinbase1, coinbase2: job.coinbase2,
                  branches: job.branches, version: job.version, bits: bits, time: time, cleanJobs: false)
    }
}
