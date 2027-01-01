import CPUScan
import Foundation

/// Tries nonces with the SHA-256 instructions of the processor.
enum CPUHasher {
    private static let resultLimit = 4096

    /// Efficiency cores only: they need hardly any power. The performance
    /// cores would take the whole Mac from 30 to 43 W at full load.
    static let workerCount: Int = {
        guard cpuscan_available() else { return 0 }
        var cores: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.perflevel1.physicalcpu", &cores, &size, nil, 0) == 0 else { return 0 }
        return Int(cores)
    }()

    static func scan(header head: Data, target: Target, startWord: UInt32, count: Int) -> [UInt32] {
        var found = [UInt32](repeating: 0, count: resultLimit)
        let hits = cpuscan(midstate(head.prefix(64)), headerTail(head), startWord, UInt32(count),
                           target.topWord, &found, UInt32(resultLimit))
        return found.prefix(Int(hits)).map(\.byteSwapped)
            .filter { target.isMet(byHash: sha256d(header(head, nonce: $0))) }
    }
}
