import CommonCrypto
import Darwin
import Foundation

// Golomb-Coded Set (GCS) filter utilities for sync.
// Hashing:
//  - Packet ID is 16 bytes (see PacketIdUtil). For GCS mapping, use h64 = first 8 bytes of SHA-256 over the 16-byte ID.
//  - Map to [1, M) by computing (h64 % M) and remapping 0 -> 1 to avoid zero-length deltas.
// Encoding (v1):
//  - Sort mapped values ascending; encode deltas (first is v0, then vi - v{i-1}) as positive integers x >= 1.
//  - Golomb-Rice with parameter P: q = (x - 1) >> P encoded as unary (q ones then a zero), then write P-bit remainder r = (x - 1) & ((1<<P)-1).
//  - Bitstream is MSB-first within each byte.
enum GCSFilter {
    // `includedCount` is how many of the input `ids` (in input order) the
    // returned filter actually encodes. It can be below `ids.count` when the
    // Golomb-Rice encoding overflows the byte budget and the tail is trimmed.
    // Callers that derive a since-cursor need this: trimming drops from the
    // input tail, so the first `includedCount` inputs are exactly what the
    // filter covers.
    struct Params { let p: Int; let m: UInt32; let data: Data; let includedCount: Int }

    /// Exact Barrett/reciprocal divider for repeated `hash % modulo` with
    /// loop-invariant `modulo >= 2`. Replaces 64-bit hardware `UDIV` with
    /// `UMULH + MSUB + CMP/CSUB` for all 64-bit inputs.
    struct FastMod {
        let modulo: UInt64
        private let reciprocal: UInt64

        init(modulo: UInt32) {
            let d = UInt64(max(1, modulo))
            self.modulo = d
            self.reciprocal = d > 1 ? (UInt64.max / d) : 0
        }

        @inline(__always)
        func bucket(forHash64 hash: UInt64) -> UInt64 {
            guard modulo > 1 else { return 0 }
            let q = hash.multipliedFullWidth(by: reciprocal).high
            var r = hash &- q &* modulo
            if r >= modulo { r &-= modulo }
            return r == 0 ? 1 : r
        }
    }

    // Highest Golomb-Rice parameter we accept from the wire. P maps to an FPR
    // of ~1/2^P; beyond 32 the remainder width exceeds any practical filter
    // and shifts in decode would silently overflow to garbage values.
    static let maxP = 32

    // Derive P from FPR (~ 1 / 2^P)
    static func deriveP(targetFpr: Double) -> Int {
        let f = max(0.000001, min(0.25, targetFpr))
        // ceil(log2(1/f))
        let p = Int(ceil(log2(1.0 / f)))
        return max(1, p)
    }

    // Estimate max elements that fit in size bytes: bits per element ~= P + 2 (approx)
    static func estimateMaxElements(sizeBytes: Int, p: Int) -> Int {
        let bits = max(8, sizeBytes * 8)
        let per = max(3, p + 2)
        return max(1, bits / per)
    }

    static func buildFilter(ids: [Data], maxBytes: Int, targetFpr: Double) -> Params {
        let p = deriveP(targetFpr: targetFpr)
        guard !ids.isEmpty else {
            return Params(p: p, m: 1, data: Data(), includedCount: 0)
        }

        let cap = estimateMaxElements(sizeBytes: maxBytes, p: p)
        let initialCount = min(ids.count, cap)
        let range = max(1, hashRange(count: initialCount, p: p))
        let fastMod = FastMod(modulo: range)

        var allMapped = [UInt64](unsafeUninitializedCapacity: initialCount) { buf, initializedCount in
            var digest = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
            for i in 0..<initialCount {
                let h = hash64UsingBuffer(ids[i], digest: &digest)
                buf[i] = fastMod.bucket(forHash64: h)
            }
            initializedCount = initialCount
        }
        return buildFilterFromMapped(&allMapped, p: p, range: range, maxBytes: maxBytes)
    }

    static func buildFilter(precomputedHashes hashes: [UInt64], maxBytes: Int, targetFpr: Double) -> Params {
        let p = deriveP(targetFpr: targetFpr)
        guard !hashes.isEmpty else {
            return Params(p: p, m: 1, data: Data(), includedCount: 0)
        }

        let cap = estimateMaxElements(sizeBytes: maxBytes, p: p)
        let initialCount = min(hashes.count, cap)
        // Modulus is fixed to the initial candidate count so `m` stays stable
        // as the tail is trimmed to fit the byte budget below.
        let range = max(1, hashRange(count: initialCount, p: p))
        let fastMod = FastMod(modulo: range)

        var allMapped = [UInt64](unsafeUninitializedCapacity: initialCount) { buf, initializedCount in
            for i in 0..<initialCount {
                buf[i] = fastMod.bucket(forHash64: hashes[i])
            }
            initializedCount = initialCount
        }
        return buildFilterFromMapped(&allMapped, p: p, range: range, maxBytes: maxBytes)
    }

    private static func buildFilterFromMapped(
        _ allMapped: inout [UInt64],
        p: Int,
        range: UInt32,
        maxBytes: Int
    ) -> Params {
        let initialCount = allMapped.count
        let modulo = UInt64(range)
        // Keep an untouched copy only if we end up trimming (rare).
        var scratch = allMapped
        sortMapped(&scratch, count: initialCount, modulo: modulo)
        var uniqueCount = normalizeMappedValuesInPlace(&scratch, count: initialCount, modulo: modulo)
        var encoded = uniqueCount > 0 ? encode(sorted: scratch, count: uniqueCount, p: p, estimatedBytes: maxBytes) : Data()

        var count = initialCount
        while encoded.count > maxBytes && count > 1 {
            count = max(1, (count * 9) / 10)
            scratch.withUnsafeMutableBufferPointer { dst in
                allMapped.withUnsafeBufferPointer { src in
                    guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                    dstBase.update(from: srcBase, count: count)
                }
            }
            sortMapped(&scratch, count: count, modulo: modulo)
            uniqueCount = normalizeMappedValuesInPlace(&scratch, count: count, modulo: modulo)
            encoded = uniqueCount > 0 ? encode(sorted: scratch, count: uniqueCount, p: p, estimatedBytes: maxBytes) : Data()
        }
        // A single element that still overflows can't be represented.
        if encoded.count > maxBytes {
            return Params(p: p, m: range, data: Data(), includedCount: 0)
        }

        return Params(p: p, m: range, data: encoded, includedCount: encoded.isEmpty ? 0 : count)
    }

    /// 2-pass 8-bit LSD radix sort for the common `modulo <= 65536` case
    /// (O(N), branchless, far faster than comparison sort in both Debug & Release),
    /// falling back to `.sort()` for larger moduli or tiny slices.
    private static func sortMapped(_ values: inout [UInt64], count: Int, modulo: UInt64) {
        guard count > 1 else { return }
        guard modulo <= 65536 && count >= 32 else {
            if count == values.count {
                values.sort()
            } else {
                values[0..<count].sort()
            }
            return
        }

        var tmp = [UInt64](repeating: 0, count: count)
        var counts = [Int](repeating: 0, count: 256)

        values.withUnsafeMutableBufferPointer { valBuf in
            tmp.withUnsafeMutableBufferPointer { tmpBuf in
                counts.withUnsafeMutableBufferPointer { cntBuf in
                    guard let vPtr = valBuf.baseAddress,
                          let tPtr = tmpBuf.baseAddress,
                          let cPtr = cntBuf.baseAddress else { return }

                    // Pass 1: low byte (bits 0..7)
                    var i = 0
                    while i < count {
                        cPtr[Int(vPtr[i] & 0xFF)] &+= 1
                        i &+= 1
                    }
                    var sum = 0
                    for b in 0..<256 {
                        let c = cPtr[b]
                        cPtr[b] = sum
                        sum &+= c
                    }
                    i = 0
                    while i < count {
                        let v = vPtr[i]
                        let bucket = Int(v & 0xFF)
                        tPtr[cPtr[bucket]] = v
                        cPtr[bucket] &+= 1
                        i &+= 1
                    }

                    // Pass 2: high byte (bits 8..15)
                    cPtr.initialize(repeating: 0, count: 256)
                    i = 0
                    while i < count {
                        cPtr[Int((tPtr[i] &>> 8) & 0xFF)] &+= 1
                        i &+= 1
                    }
                    sum = 0
                    for b in 0..<256 {
                        let c = cPtr[b]
                        cPtr[b] = sum
                        sum &+= c
                    }
                    i = 0
                    while i < count {
                        let v = tPtr[i]
                        let bucket = Int((v &>> 8) & 0xFF)
                        vPtr[cPtr[bucket]] = v
                        cPtr[bucket] &+= 1
                        i &+= 1
                    }
                }
            }
        }
    }

    static func decodeToSortedSet(p: Int, m: UInt32, data: Data) -> [UInt64] {
        // Reject out-of-range parameters rather than decoding garbage: callers
        // treat the result as "peer has nothing" and fall back to sending data.
        guard p >= 1, p <= maxP, m > 1, !data.isEmpty else { return [] }
        return data.withUnsafeBytes { raw -> [UInt64] in
            guard let base = raw.baseAddress else { return [] }
            let totalBytes = raw.count
            let bytes = base.assumingMemoryBound(to: UInt8.self)

            let maxItems = max(1, (totalBytes &* 8) / (p &+ 1))
            var values = [UInt64]()
            values.reserveCapacity(min(maxItems, max(16, (totalBytes &* 8) / max(3, p &+ 2))))

            var byteIndex = 0
            var accBits: UInt64 = 0
            var bitsAvailable = 0

            @inline(__always)
            func refill() {
                if bitsAvailable == 0 && byteIndex &+ 8 <= totalBytes {
                    accBits = raw.loadUnaligned(fromByteOffset: byteIndex, as: UInt64.self).bigEndian
                    byteIndex &+= 8
                    bitsAvailable = 64
                    return
                }
                while bitsAvailable <= 56 && byteIndex < totalBytes {
                    accBits = (accBits &<< 8) | UInt64(bytes[byteIndex])
                    byteIndex &+= 1
                    bitsAvailable &+= 8
                }
            }

            refill()

            var running: UInt64 = 0
            let limit = UInt64(m)
            let pShift = UInt64(p)
            let remMask: UInt64 = (UInt64(1) &<< pShift) &- 1

            while true {
                // Read unary quotient q (count of 1-bits before terminating 0-bit)
                var q: UInt64 = 0
                while true {
                    if bitsAvailable == 0 {
                        refill()
                        if bitsAvailable == 0 { return values }
                    }
                    let aligned = accBits &<< UInt64(64 &- bitsAvailable)
                    let ones = (~aligned).leadingZeroBitCount
                    if ones < bitsAvailable {
                        bitsAvailable &-= (ones &+ 1)
                        q &+= UInt64(ones)
                        break
                    }
                    q &+= UInt64(bitsAvailable)
                    bitsAvailable = 0
                }

                // Read p-bit remainder r
                if bitsAvailable < p {
                    refill()
                    if bitsAvailable < p { return values }
                }
                bitsAvailable &-= p
                let r = (accBits &>> UInt64(bitsAvailable)) & remMask

                let x = (q &<< pShift) &+ r &+ 1
                running &+= x
                if running >= limit { break }
                values.append(running)
            }
            return values
        }
    }

    static func contains(sortedValues: [UInt64], candidate: UInt64) -> Bool {
        var lo = 0
        var hi = sortedValues.count - 1
        while lo <= hi {
            let mid = (lo &+ hi) &>> 1
            let v = sortedValues[mid]
            if v == candidate { return true }
            if v < candidate { lo = mid &+ 1 } else { hi = mid &- 1 }
        }
        return false
    }

    static func bucket(for id: Data, modulus m: UInt32) -> UInt64 {
        bucket(forHash64: hash64(id), modulus: m)
    }

    static func bucket(forHash64 h: UInt64, modulus m: UInt32) -> UInt64 {
        let modulo = UInt64(max(1, m))
        guard modulo > 1 else { return 0 }
        return mapHash(h, modulo: modulo)
    }

    static func hash64(_ id16: Data) -> UInt64 {
        var digest = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        return hash64UsingBuffer(id16, digest: &digest)
    }

    @inline(__always)
    private static func hash64UsingBuffer(
        _ id16: Data,
        digest: inout (UInt64, UInt64, UInt64, UInt64)
    ) -> UInt64 {
        id16.withUnsafeBytes { raw in
            withUnsafeMutableBytes(of: &digest) { out in
                _ = CC_SHA256(raw.baseAddress, CC_LONG(raw.count), out.baseAddress?.assumingMemoryBound(to: UInt8.self))
            }
        }
        return digest.0.bigEndian & 0x7fff_ffff_ffff_ffff
    }

    private static func hashRange(count: Int, p: Int) -> UInt32 {
        guard count > 0 else { return 1 }
        if p >= 64 { return UInt32.max }
        let multiplier = UInt64(1) << UInt64(p)
        let (product, overflow) = UInt64(count).multipliedReportingOverflow(by: multiplier)
        if overflow { return UInt32.max }
        if product == 0 { return 1 }
        return product > UInt64(UInt32.max) ? UInt32.max : UInt32(product)
    }

    @inline(__always)
    private static func mapHash(_ hash: UInt64, modulo: UInt64) -> UInt64 {
        guard modulo > 1 else { return 0 }
        let value = hash % modulo
        return value == 0 ? 1 : value
    }

    private static func normalizeMappedValuesInPlace(_ values: inout [UInt64], count: Int, modulo: UInt64) -> Int {
        guard modulo > 1, count > 0 else { return 0 }
        let maxVal = modulo &- 1
        var writeIdx = 0
        var last: UInt64 = 0
        values.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            var readIdx = 0
            while readIdx < count {
                let raw = ptr[readIdx]
                let normalized = raw < maxVal ? raw : maxVal
                if normalized > last {
                    ptr[writeIdx] = normalized
                    writeIdx &+= 1
                    last = normalized
                }
                readIdx &+= 1
            }
        }
        return writeIdx
    }

    private static func encode(sorted: [UInt64], count: Int, p: Int, estimatedBytes: Int) -> Data {
        var writer = BitWriter(capacity: max(64, estimatedBytes + 32))
        var prev: UInt64 = 0
        let pShift = UInt64(p)
        let mask: UInt64 = (p >= 64) ? ~0 : ((UInt64(1) << pShift) &- 1)
        let canCombineZeroAndRem = p <= 32
        let zeroPlusRemBits = p &+ 1

        sorted.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            var i = 0
            while i < count {
                let v = ptr[i]
                let delta = v &- prev
                prev = v
                let xMinus1 = delta &- 1
                let q = xMinus1 &>> pShift
                let r = xMinus1 & mask
                if q > 0 { writer.writeOnes(count: Int(q)) }
                if canCombineZeroAndRem {
                    // Bit `p` of `r` is 0, so writing `p + 1` bits emits the unary
                    // terminating 0 followed immediately by the `p`-bit remainder.
                    writer.writeBitsFast(value: r, count: zeroPlusRemBits)
                } else {
                    writer.writeBit(0)
                    writer.writeBits(value: r, count: p)
                }
                i &+= 1
            }
        }
        return writer.finishToData()
    }

    // MARK: - Bit helpers (MSB-first, direct raw-buffer writes, zero final copy)
    private struct BitWriter {
        private var buffer: UnsafeMutablePointer<UInt8>
        private var capacity: Int
        private var byteCount: Int = 0
        private var acc: UInt64 = 0
        private var nbits: Int = 0

        init(capacity: Int) {
            let cap = max(64, capacity)
            self.capacity = cap
            guard let raw = malloc(cap) else {
                preconditionFailure("GCSFilter.BitWriter malloc(\(cap)) failed")
            }
            self.buffer = raw.assumingMemoryBound(to: UInt8.self)
        }

        @inline(__always)
        private mutating func ensureCapacity(additional: Int) {
            let needed = byteCount &+ additional
            guard needed > capacity else { return }
            let newCap = max(needed, capacity &* 2)
            guard let resized = realloc(buffer, newCap) else {
                preconditionFailure("GCSFilter.BitWriter realloc(\(newCap)) failed")
            }
            buffer = resized.assumingMemoryBound(to: UInt8.self)
            capacity = newCap
        }

        @inline(__always)
        private mutating func flushBytes() {
            if nbits >= 32 {
                ensureCapacity(additional: 8)
                while nbits >= 32 {
                    nbits &-= 32
                    let word = UInt32(truncatingIfNeeded: acc &>> UInt64(nbits)).bigEndian
                    UnsafeMutableRawPointer(buffer.advanced(by: byteCount)).storeBytes(of: word, as: UInt32.self)
                    byteCount &+= 4
                }
            }
            if nbits >= 8 {
                ensureCapacity(additional: 4)
                while nbits >= 8 {
                    nbits &-= 8
                    buffer[byteCount] = UInt8(truncatingIfNeeded: acc &>> UInt64(nbits))
                    byteCount &+= 1
                }
            }
        }

        @inline(__always)
        mutating func writeBit(_ bit: Int) {
            acc = (acc &<< 1) | UInt64(bit & 1)
            nbits &+= 1
            if nbits >= 32 { flushBytes() }
        }

        @inline(__always)
        mutating func writeOnes(count: Int) {
            var remaining = count
            while remaining > 0 {
                let chunk = min(remaining, 31)
                let ones = (UInt64(1) &<< UInt64(chunk)) &- 1
                acc = (acc &<< UInt64(chunk)) | ones
                nbits &+= chunk
                if nbits >= 32 { flushBytes() }
                remaining &-= chunk
            }
        }

        @inline(__always)
        mutating func writeBitsFast(value: UInt64, count: Int) {
            if nbits &+ count > 64 { flushBytes() }
            acc = (acc &<< UInt64(count)) | value
            nbits &+= count
            if nbits >= 32 { flushBytes() }
        }

        @inline(__always)
        mutating func writeBits(value: UInt64, count: Int) {
            guard count > 0 else { return }
            if count <= 33 {
                let mask = (UInt64(1) &<< UInt64(count)) &- 1
                writeBitsFast(value: value & mask, count: count)
            } else {
                for i in stride(from: count - 1, through: 0, by: -1) {
                    writeBit(Int((value &>> UInt64(i)) & 1))
                }
            }
        }

        mutating func finishToData() -> Data {
            flushBytes()
            if nbits > 0 {
                ensureCapacity(additional: 1)
                buffer[byteCount] = UInt8(truncatingIfNeeded: acc &<< UInt64(8 &- nbits))
                byteCount &+= 1
                nbits = 0
                acc = 0
            }
            return Data(bytesNoCopy: buffer, count: byteCount, deallocator: .free)
        }
    }
}
