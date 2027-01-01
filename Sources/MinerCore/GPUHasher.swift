import Foundation
import Metal

public enum MinerError: LocalizedError {
    case noGPU, gpuFailed(String), lineTooLong

    public var errorDescription: String? {
        switch self {
        case .noGPU: String(localized: "No usable GPU found.")
        case .gpuFailed(let reason): String(localized: "GPU error: \(reason)")
        case .lineTooLong: String(localized: "The pool sent an unexpectedly long message.")
        }
    }
}

/// Tries nonces on the GPU. Every hit is recomputed on the CPU with CryptoKit
/// before it counts.
public final class GPUHasher {
    /// How many headers the GPU hashes together.
    static let lanes = 4

    struct Hit: Hashable {
        let lane: Int
        let nonce: UInt32
    }

    private static let resultLimit = 4096
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let results: MTLBuffer
    private var pipelines: [Int: MTLComputePipelineState] = [:]

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let results = device.makeBuffer(length: 4 * (2 * Self.resultLimit + 1), options: .storageModeShared)
        else { throw MinerError.noGPU }
        self.device = device
        self.queue = queue
        self.results = results
        _ = try pipeline(lanes: Self.lanes)
    }

    private func pipeline(lanes: Int) throws -> MTLComputePipelineState {
        if let known = pipelines[lanes] { return known }
        let library = try device.makeLibrary(source: kernelSource(lanes: lanes), options: nil)
        guard let function = library.makeFunction(name: "scan") else { throw MinerError.noGPU }
        let new = try device.makeComputePipelineState(function: function)
        pipelines[lanes] = new
        return new
    }

    /// Checks `count` nonces from `startWord` for every header. The headers may
    /// only differ in their first 64 bytes.
    func scan(headers: [Data], target: Target, startWord: UInt32, count: Int) throws -> [Hit] {
        precondition(Set(headers.map { $0.suffix(16) }).count == 1)
        let pipeline = try pipeline(lanes: headers.count)
        let params = headers.flatMap { midstate($0.prefix(64)) } + headerTail(headers[0])
            + [startWord, target.topWord, UInt32(Self.resultLimit)]
        let output = results.contents().bindMemory(to: UInt32.self, capacity: 2 * Self.resultLimit + 1)
        output[0] = 0
        guard let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else {
            throw MinerError.gpuFailed("no command buffer")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setBytes(params, length: params.count * 4, index: 0)
        encoder.setBuffer(results, offset: 0, index: 1)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: pipeline.maxTotalThreadsPerThreadgroup, height: 1, depth: 1))
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        if let error = buffer.error { throw MinerError.gpuFailed(error.localizedDescription) }
        return (0..<min(Int(output[0]), Self.resultLimit))
            .map { Hit(lane: Int(output[2 * $0 + 2]), nonce: output[2 * $0 + 1].byteSwapped) }
            .filter { target.isMet(byHash: sha256d(header(headers[$0.lane], nonce: $0.nonce))) }
    }
}
