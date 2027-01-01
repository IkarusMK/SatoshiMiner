import Foundation

private let kernelConstants = """
constant uint K[64] = {
0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};
"""

private let kernelMacros = """
#define ROR(x,n) rotate((x), uint(32-(n)))
#define SUM0(x) (ROR(x,2)^ROR(x,13)^ROR(x,22))
#define SUM1(x) (ROR(x,6)^ROR(x,11)^ROR(x,25))
#define SIG0(x) (ROR(x,7)^ROR(x,18)^((x)>>3))
#define SIG1(x) (ROR(x,17)^ROR(x,19)^((x)>>10))
"""

/// The GPU kernel, unrolled as text. Compiled at launch, so building the app
/// needs no separate Metal toolchain.
///
/// `lanes` block headers that only differ in their first 64 bytes run
/// together: the message schedule of the first pass depends only on the rest
/// and is computed once for all of them.
/// Result: found[0] = count, then nonce word and header number for each hit.
func kernelSource(lanes: Int) -> String {
    let names = ["a", "b", "c", "d", "e", "f", "g", "h"]
    let initial = ["0x6a09e667", "0xbb67ae85", "0x3c6ef372", "0xa54ff53a",
                   "0x510e527f", "0x9b05688c", "0x1f83d9ab", "0x5be0cd19"]

    /// The names rotate instead of the eight values. `ab` keeps a^b for the
    /// next round, which saves a step there.
    func round(_ i: Int, _ lane: String, _ input: String) -> String {
        let v = (0..<8).map { names[(($0 - i) % 8 + 8) % 8] + lane }
        return """
        { uint t = \(v[7]) + SUM1(\(v[4])) + (\(v[6])^(\(v[4])&(\(v[5])^\(v[6])))) + \(input); \(v[3]) += t;
          uint q = \(v[0])^\(v[1]); \(v[7]) = t + SUM0(\(v[0])) + (\(v[1])^(q&ab\(lane))); ab\(lane) = q; }

        """
    }
    func schedule(_ i: Int, _ w: String) -> String {
        guard i >= 16 else { return "" }
        return "\(w)[\(i & 15)] += SIG1(\(w)[\((i + 14) & 15)]) + \(w)[\((i + 9) & 15)] + SIG0(\(w)[\((i + 1) & 15)]);\n"
    }
    func declare(_ lane: String, _ values: [String]) -> String {
        "uint " + zip(names, values).map { "\($0)\(lane)=\($1)" }.joined(separator: ",")
            + "; uint ab\(lane) = b\(lane)^c\(lane);\n"
    }
    func mid(_ lane: Int) -> [String] { (0..<8).map { "p.mid[\(lane * 8 + $0)]" } }

    let first = (0..<64).map { i in
        schedule(i, "w") + "{ uint input = K[\(i)]+w[\(i & 15)];\n"
            + (0..<lanes).map { round(i, "\($0)", "input") }.joined() + "}\n"
    }.joined()
    // After round 61 the last word of the hash is final; it sits in h.
    let secondRounds = (0..<61).map { schedule($0, "v") + round($0, "", "K[\($0)]+v[\($0 & 15)]") }.joined()
    let second = (0..<lanes).map { lane in
        """
        { uint v[16] = {\(zip(names, mid(lane)).map { "\($0)\(lane)+\($1)" }.joined(separator: ",")),
                        0x80000000,0,0,0,0,0,0,256};
          \(declare("", initial))
          \(secondRounds)
          uint value = as_type<uint>(as_type<uchar4>(h + \(initial[7])).wzyx);
          if (value <= p.top) {
            uint slot = atomic_fetch_add_explicit(&found[0], 1, memory_order_relaxed);
            if (slot < p.limit) {
              atomic_store_explicit(&found[2*slot+1], word, memory_order_relaxed);
              atomic_store_explicit(&found[2*slot+2], \(lane), memory_order_relaxed);
            }
          } }

        """
    }.joined()
    return """
    #include <metal_stdlib>
    using namespace metal;
    \(kernelConstants)
    \(kernelMacros)
    struct Params { uint mid[\(lanes * 8)]; uint tail[3]; uint start; uint top; uint limit; };
    kernel void scan(constant Params& p [[buffer(0)]],
                     device atomic_uint* found [[buffer(1)]],
                     uint gid [[thread_position_in_grid]]) {
      uint word = p.start + gid;
      uint w[16] = {p.tail[0], p.tail[1], p.tail[2], word, 0x80000000,0,0,0,0,0,0,0,0,0,0,640};
      \((0..<lanes).map { declare("\($0)", mid($0)) }.joined())
      \(first)
      \(second)
    }
    """
}

private let roundConstants: [UInt32] = {
    let start = kernelConstants.range(of: "K[64] = {")!.upperBound
    let end = kernelConstants.range(of: "};", range: start..<kernelConstants.endIndex)!.lowerBound
    return kernelConstants[start..<end].split(whereSeparator: { $0 == "," || $0 == "\n" })
        .map { UInt32($0.dropFirst(2), radix: 16)! }
}()

func bigEndianWords(_ data: Data) -> [UInt32] {
    let bytes = [UInt8](data)
    return stride(from: 0, to: bytes.count, by: 4).map {
        UInt32(bytes[$0]) << 24 | UInt32(bytes[$0 + 1]) << 16 | UInt32(bytes[$0 + 2]) << 8 | UInt32(bytes[$0 + 3])
    }
}

/// The three words between the first 64 bytes and the nonce.
func headerTail(_ head: Data) -> [UInt32] {
    bigEndianWords(head[(head.startIndex + 64)..<(head.startIndex + 76)])
}

/// SHA-256 state after the first 64 bytes. The same for every nonce.
func midstate(_ block: Data) -> [UInt32] {
    let initial: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                             0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    func ror(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
    var w = bigEndianWords(block)
    for i in 16..<64 {
        let s0 = ror(w[i - 15], 7) ^ ror(w[i - 15], 18) ^ w[i - 15] >> 3
        let s1 = ror(w[i - 2], 17) ^ ror(w[i - 2], 19) ^ w[i - 2] >> 10
        w.append(w[i - 16] &+ s0 &+ w[i - 7] &+ s1)
    }
    var s = initial
    for i in 0..<64 {
        let choice = (s[4] & s[5]) ^ (~s[4] & s[6])
        let majority = (s[0] & s[1]) ^ (s[0] & s[2]) ^ (s[1] & s[2])
        let t1 = s[7] &+ (ror(s[4], 6) ^ ror(s[4], 11) ^ ror(s[4], 25)) &+ choice &+ roundConstants[i] &+ w[i]
        let t2 = (ror(s[0], 2) ^ ror(s[0], 13) ^ ror(s[0], 22)) &+ majority
        s = [t1 &+ t2, s[0], s[1], s[2], s[3] &+ t1, s[4], s[5], s[6]]
    }
    return zip(s, initial).map { $0 &+ $1 }
}
