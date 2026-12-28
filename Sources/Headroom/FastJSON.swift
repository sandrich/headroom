import Foundation
import Darwin
import os

// MARK: - Zero-Copy Byte Span

/// Non-owning slice into a memory-mapped file or byte buffer. Only valid while its backing buffer is alive.
struct ByteSpan {
    let base: UnsafePointer<UInt8>
    let count: Int

    @inline(__always)
    func equalsASCII(_ lit: StaticString) -> Bool {
        let n = lit.utf8CodeUnitCount
        guard count == n else { return false }
        return memcmp(base, lit.utf8Start, n) == 0
    }

    @inline(__always)
    func startsWithASCII(_ lit: StaticString) -> Bool {
        let n = lit.utf8CodeUnitCount
        guard count >= n else { return false }
        return memcmp(base, lit.utf8Start, n) == 0
    }

    @inline(__always)
    func endsWithASCII(_ lit: StaticString) -> Bool {
        let n = lit.utf8CodeUnitCount
        guard count >= n else { return false }
        return memcmp(base + (count - n), lit.utf8Start, n) == 0
    }

    @inline(__always)
    func prefix(_ k: Int) -> ByteSpan {
        ByteSpan(base: base, count: k)
    }

    @inline(__always)
    func makeString() -> String {
        String(decoding: UnsafeBufferPointer(start: base, count: count), as: UTF8.self)
    }
}

// MARK: - SIMD Substring Prefilter

/// Two-byte SIMD16 substring prefilter with `memcmp` verification.
/// macOS `libSystem`'s `memmem` is scalar, so scanning multi-GB transcripts with SIMD16 is ~3x faster on both arm64 and x86_64.
struct SIMDNeedle {
    let bytes: [UInt8]
    let off1: Int
    let off2: Int

    init(_ literal: String, off1: Int, off2: Int) {
        self.bytes = Array(literal.utf8)
        self.off1 = off1
        self.off2 = off2
    }

    @inline(__always)
    private static func load16(_ p: UnsafePointer<UInt8>) -> SIMD16<UInt8> {
        var v = SIMD16<UInt8>()
        withUnsafeMutableBytes(of: &v) { dst in
            dst.copyMemory(from: UnsafeRawBufferPointer(start: p, count: 16))
        }
        return v
    }

    @inline(__always)
    func contained(in base: UnsafePointer<UInt8>, count len: Int) -> Bool {
        let nLen = bytes.count
        guard len >= nLen else { return false }
        let limit = len - nLen + 1
        let b1 = bytes[off1]
        let b2 = bytes[off2]
        let v1 = SIMD16<UInt8>(repeating: b1)
        let v2 = SIMD16<UInt8>(repeating: b2)

        return bytes.withUnsafeBufferPointer { needlePtr in
            guard let needle = needlePtr.baseAddress else { return false }
            var i = 0
            while i + 16 <= limit {
                let eq = (Self.load16(base + i + off1) .== v1) .& (Self.load16(base + i + off2) .== v2)
                if any(eq) {
                    for lane in 0..<16 where eq[lane] {
                        if memcmp(base + i + lane, needle, nLen) == 0 { return true }
                    }
                }
                i &+= 16
            }
            while i < limit {
                if base[i + off1] == b1 && base[i + off2] == b2 && memcmp(base + i, needle, nLen) == 0 {
                    return true
                }
                i &+= 1
            }
            return false
        }
    }
}

// MARK: - Zero-Copy ISO-8601 Byte Parser

/// Fast zero-allocation ISO-8601 parser over UTF-8 bytes (`YYYY-MM-DDTHH:MM:SS[.fff](Z|[+-]HH:MM)`).
/// Returns whole unix seconds, matching `Int(date.timeIntervalSince1970)`.
@inline(__always)
func parseISO8601Seconds(_ s: ByteSpan) -> Int? {
    let n = s.count
    let b = s.base
    guard n >= 20,
          b[4] == 0x2D, b[7] == 0x2D,
          (b[10] == 0x54 || b[10] == 0x74 || b[10] == 0x20),
          b[13] == 0x3A, b[16] == 0x3A else { return nil }

    @inline(__always)
    func digits(_ from: Int, _ to: Int) -> Int? {
        var v = 0
        var i = from
        while i < to {
            let c = b[i]
            guard c >= 0x30 && c <= 0x39 else { return nil }
            v = v &* 10 &+ Int(c &- 0x30)
            i &+= 1
        }
        return v
    }

    guard let y = digits(0, 4), let mo = digits(5, 7), let d = digits(8, 10),
          let h = digits(11, 13), let mi = digits(14, 16), let sec = digits(17, 19),
          mo >= 1 && mo <= 12 && d >= 1 && d <= 31 && h < 24 && mi < 60 && sec < 60 else { return nil }

    var pos = 19
    if pos < n && b[pos] == 0x2E { // '.'
        pos &+= 1
        while pos < n && b[pos] >= 0x30 && b[pos] <= 0x39 { pos &+= 1 }
    }

    var tzOffset = 0
    if pos < n && (b[pos] == 0x5A || b[pos] == 0x7A) { // 'Z'/'z'
        guard pos + 1 == n else { return nil }
    } else if pos < n && (b[pos] == 0x2B || b[pos] == 0x2D) { // '+'/'-'
        let sign = b[pos] == 0x2B ? 1 : -1
        if pos + 6 == n && b[pos + 3] == 0x3A {
            guard let th = digits(pos + 1, pos + 3), let tm = digits(pos + 4, pos + 6), th < 24, tm < 60 else { return nil }
            tzOffset = sign * (th * 3600 + tm * 60)
        } else if pos + 5 == n {
            guard let th = digits(pos + 1, pos + 3), let tm = digits(pos + 3, pos + 5), th < 24, tm < 60 else { return nil }
            tzOffset = sign * (th * 3600 + tm * 60)
        } else {
            return nil
        }
    } else {
        return nil
    }

    // Howard Hinnant's days_from_civil (proleptic Gregorian calendar).
    let yy = mo <= 2 ? y - 1 : y
    let era = yy >= 0 ? yy / 400 : (yy - 399) / 400
    let yoe = yy - era * 400
    let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + d - 1
    let days = era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
    return days * 86400 + h * 3600 + mi * 60 + sec - tzOffset
}

// MARK: - Zero-Copy Byte-Level JSON Pull Parser

/// Single-pass pull parser over raw UTF-8 JSON bytes. Skips unwanted values (such as giant assistant
/// `content` arrays and tool outputs) in-place with `memchr` and zero heap allocations.
struct JSONPull {
    let base: UnsafePointer<UInt8>
    let end: Int
    var pos: Int = 0

    @inline(__always)
    init(_ base: UnsafePointer<UInt8>, count: Int) {
        self.base = base
        self.end = count
    }

    @inline(__always)
    mutating func skipWS() {
        while pos < end {
            let c = base[pos]
            if c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A {
                pos &+= 1
            } else {
                break
            }
        }
    }

    @inline(__always)
    mutating func peekByte() -> UInt8? {
        skipWS()
        return pos < end ? base[pos] : nil
    }

    @inline(__always)
    mutating func enterObject() -> Bool {
        skipWS()
        guard pos < end && base[pos] == 0x7B else { return false } // '{'
        pos &+= 1
        return true
    }

    @inline(__always)
    mutating func enterArray() -> Bool {
        skipWS()
        guard pos < end && base[pos] == 0x5B else { return false } // '['
        pos &+= 1
        return true
    }

    /// Reads the next object key (raw span inside quotes) and consumes ':'. Returns nil at '}'.
    @inline(__always)
    mutating func nextKey() -> ByteSpan? {
        skipWS()
        guard pos < end else { return nil }
        if base[pos] == 0x7D { // '}'
            pos &+= 1
            return nil
        }
        if base[pos] == 0x2C { // ','
            pos &+= 1
            skipWS()
        }
        guard let key = scanQuotedSpan() else { return nil }
        skipWS()
        guard pos < end && base[pos] == 0x3A else { return nil } // ':'
        pos &+= 1
        return key
    }

    /// Advances to the next array element; returns false and consumes ']' at the end of the array.
    @inline(__always)
    mutating func hasNextElem() -> Bool {
        skipWS()
        guard pos < end else { return false }
        if base[pos] == 0x5D { // ']'
            pos &+= 1
            return false
        }
        if base[pos] == 0x2C { // ','
            pos &+= 1
            skipWS()
        }
        return pos < end && base[pos] != 0x5D
    }

    /// Scans a quoted JSON string using `memchr` to jump quickly over long strings.
    @inline(__always)
    mutating func scanQuotedSpan() -> ByteSpan? {
        skipWS()
        guard pos < end && base[pos] == 0x22 else { return nil } // '"'
        pos &+= 1
        let start = pos
        while pos < end {
            guard let q = memchr(base + pos, 0x22, end - pos) else {
                pos = end
                return nil
            }
            let qIdx = base.distance(to: q.assumingMemoryBound(to: UInt8.self))
            // An odd number of immediately preceding backslashes means the quote is escaped.
            var bs = 0
            var k = qIdx &- 1
            while k >= start && base[k] == 0x5C {
                bs &+= 1
                k &-= 1
            }
            if (bs & 1) == 0 {
                pos = qIdx &+ 1
                return ByteSpan(base: base + start, count: qIdx - start)
            }
            pos = qIdx &+ 1
        }
        return nil
    }

    /// Reads a raw string span, or skips any non-string value and returns nil.
    @inline(__always)
    mutating func readOptRawSpan() -> ByteSpan? {
        guard peekByte() == 0x22 else {
            _ = skipValue()
            return nil
        }
        return scanQuotedSpan()
    }

    /// Reads a JSON string (unescaping only if `\` appears), or skips any non-string value and returns nil.
    @inline(__always)
    mutating func readOptString(scratch: inout [UInt8]) -> String? {
        guard let span = readOptRawSpan() else { return nil }
        if memchr(span.base, 0x5C, span.count) == nil {
            return span.makeString()
        }
        return unescapeJSONString(span, scratch: &scratch)
    }

    /// Reads an integer JSON number, or skips any non-numeric value and returns 0.
    @inline(__always)
    mutating func readIntOrSkip() -> Int {
        skipWS()
        guard pos < end else { return 0 }
        let c = base[pos]
        guard (c >= 0x30 && c <= 0x39) || c == 0x2D else {
            _ = skipValue()
            return 0
        }
        var neg = false
        if c == 0x2D {
            neg = true
            pos &+= 1
        }
        var v = 0
        while pos < end {
            let d = base[pos]
            if d >= 0x30 && d <= 0x39 {
                v = v &* 10 &+ Int(d &- 0x30)
                pos &+= 1
            } else {
                break
            }
        }
        // Consume any fractional or exponent suffix safely.
        if pos < end && (base[pos] == 0x2E || base[pos] == 0x65 || base[pos] == 0x45) {
            while pos < end {
                let d = base[pos]
                if (d >= 0x30 && d <= 0x39) || d == 0x2E || d == 0x65 || d == 0x45 || d == 0x2B || d == 0x2D {
                    pos &+= 1
                } else {
                    break
                }
            }
        }
        return neg ? -v : v
    }

    /// Skips any JSON value in-place with zero allocations.
    @inline(__always)
    mutating func skipValue() -> Bool {
        skipWS()
        guard pos < end else { return false }
        let c = base[pos]
        if c == 0x22 {
            return scanQuotedSpan() != nil
        }
        if c == 0x7B || c == 0x5B {
            var depth = 1
            pos &+= 1
            while pos < end && depth > 0 {
                let ch = base[pos]
                if ch == 0x22 {
                    guard scanQuotedSpan() != nil else { return false }
                } else if ch == 0x7B || ch == 0x5B {
                    depth &+= 1
                    pos &+= 1
                } else if ch == 0x7D || ch == 0x5D {
                    depth &-= 1
                    pos &+= 1
                } else {
                    pos &+= 1
                }
            }
            return depth == 0
        }
        while pos < end {
            let ch = base[pos]
            if ch == 0x2C || ch == 0x7D || ch == 0x5D || ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D {
                break
            }
            pos &+= 1
        }
        return true
    }
}

private func hexVal(_ b: UInt8) -> UInt32? {
    if b >= 0x30 && b <= 0x39 { return UInt32(b - 0x30) }
    if b >= 0x61 && b <= 0x66 { return UInt32(b - 0x61 + 10) }
    if b >= 0x41 && b <= 0x46 { return UInt32(b - 0x41 + 10) }
    return nil
}

private func parseHex4(_ b: UnsafePointer<UInt8>, at offset: Int) -> UInt32? {
    guard let a = hexVal(b[offset]), let c = hexVal(b[offset + 1]),
          let d = hexVal(b[offset + 2]), let e = hexVal(b[offset + 3]) else { return nil }
    return (a << 12) | (c << 8) | (d << 4) | e
}

func unescapeJSONString(_ span: ByteSpan, scratch: inout [UInt8]) -> String {
    scratch.removeAll(keepingCapacity: true)
    scratch.reserveCapacity(span.count)
    var i = 0
    let n = span.count
    let b = span.base
    while i < n {
        let c = b[i]
        if c == 0x5C && i + 1 < n {
            i &+= 1
            let e = b[i]
            switch e {
            case 0x22: scratch.append(0x22) // "
            case 0x5C: scratch.append(0x5C) // \
            case 0x2F: scratch.append(0x2F) // /
            case 0x62: scratch.append(0x08) // b
            case 0x66: scratch.append(0x0C) // f
            case 0x6E: scratch.append(0x0A) // n
            case 0x72: scratch.append(0x0D) // r
            case 0x74: scratch.append(0x09) // t
            case 0x75: // \uXXXX (including UTF-16 surrogate pairs)
                if i + 4 < n, let hi = parseHex4(b, at: i + 1) {
                    i &+= 4
                    if (0xD800...0xDBFF).contains(hi), i + 6 < n,
                       b[i + 1] == 0x5C, b[i + 2] == 0x75,
                       let lo = parseHex4(b, at: i + 3), (0xDC00...0xDFFF).contains(lo) {
                        let cp = 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)
                        if let scalar = UnicodeScalar(cp) {
                            for u in scalar.utf8 { scratch.append(u) }
                        }
                        i &+= 6
                    } else if let scalar = UnicodeScalar(hi) {
                        for u in scalar.utf8 { scratch.append(u) }
                    }
                }
            default:
                scratch.append(e)
            }
            i &+= 1
        } else {
            scratch.append(c)
            i &+= 1
        }
    }
    return String(decoding: scratch, as: UTF8.self)
}

// MARK: - Streaming RFC 8259 JSON Writer

/// Zero-reflection JSON byte writer used for persisting `claude-ledger.json` ~10x faster than `JSONEncoder`.
struct FastJSONWriter {
    var buf: [UInt8]
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    init(capacity: Int = 65_536) {
        buf = []
        buf.reserveCapacity(capacity)
    }

    @inline(__always)
    mutating func writeASCII(_ s: StaticString) {
        buf.append(contentsOf: UnsafeBufferPointer(start: s.utf8Start, count: s.utf8CodeUnitCount))
    }

    @inline(__always)
    mutating func writeByte(_ b: UInt8) { buf.append(b) }

    @inline(__always)
    mutating func writeInt(_ v: Int) {
        if v == 0 { buf.append(0x30); return }
        if v == Int.min { writeASCII("-9223372036854775808"); return }
        var x = v
        if x < 0 { buf.append(0x2D); x = -x }
        writeUInt64(UInt64(x))
    }

    @inline(__always)
    mutating func writeInt64(_ v: Int64) {
        writeInt(Int(v))
    }

    @inline(__always)
    mutating func writeUInt64(_ v: UInt64) {
        if v == 0 { buf.append(0x30); return }
        var x = v
        var tmp: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                  UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &tmp) { raw in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var i = 20
            while x > 0 {
                i &-= 1
                p[i] = UInt8(0x30 &+ (x % 10))
                x /= 10
            }
            buf.append(contentsOf: UnsafeBufferPointer(start: p + i, count: 20 - i))
        }
    }

    @inline(__always)
    mutating func writeDouble(_ v: Double) {
        let s = v.isFinite ? String(v) : "0"
        buf.append(contentsOf: s.utf8)
    }

    @inline(__always)
    mutating func writeString(_ s: String) {
        buf.append(0x22)
        for b in s.utf8 {
            if b == 0x22 { buf.append(0x5C); buf.append(0x22) }
            else if b == 0x5C { buf.append(0x5C); buf.append(0x5C) }
            else if b < 0x20 {
                switch b {
                case 0x08: buf.append(0x5C); buf.append(0x62)
                case 0x0C: buf.append(0x5C); buf.append(0x66)
                case 0x0A: buf.append(0x5C); buf.append(0x6E)
                case 0x0D: buf.append(0x5C); buf.append(0x72)
                case 0x09: buf.append(0x5C); buf.append(0x74)
                default:
                    buf.append(contentsOf: [0x5C, 0x75, 0x30, 0x30,
                                            Self.hexDigits[Int(b >> 4)], Self.hexDigits[Int(b & 0x0F)]])
                }
            } else {
                buf.append(b)
            }
        }
        buf.append(0x22)
    }
}

// MARK: - Mapped File Scanner & Parallel Work-Stealing Map

/// Memory-maps `path` read-only and scans complete newline-terminated lines from `offset`.
/// Advises `MADV_SEQUENTIAL` only on the unread tail so incremental refreshes never fault earlier pages.
func scanMappedLines(_ path: String, from offset: UInt64, _ body: (UnsafePointer<UInt8>, Int) -> Void) -> UInt64 {
    let fd = open(path, O_RDONLY)
    guard fd >= 0 else { return offset }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0 else { return offset }
    let n = Int(st.st_size)
    guard n > 0, UInt64(n) > offset else { return offset }
    let ptr = mmap(nil, n, PROT_READ, MAP_PRIVATE, fd, 0)
    guard ptr != MAP_FAILED, let ptr else { return offset }
    defer { munmap(ptr, n) }

    let pageMask = Int(getpagesize()) - 1
    let adviseStart = Int(offset) & ~pageMask
    if n > adviseStart {
        madvise(ptr.advanced(by: adviseStart), n - adviseStart, MADV_SEQUENTIAL)
    }

    let base = ptr.assumingMemoryBound(to: UInt8.self)
    var start = Int(offset)
    while start < n, let nl = memchr(base + start, 0x0A, n - start) {
        let end = base.distance(to: nl.assumingMemoryBound(to: UInt8.self))
        if end > start {
            body(base + start, end - start)
        }
        start = end + 1
    }
    return UInt64(start)
}

/// Parallel work-stealing map over `items` in chunks of `chunkSize`.
/// Falls back to direct sequential iteration for 0 or 1 item to avoid dispatch overhead on incremental refreshes.
func parMapDynamic<T, U>(_ items: [T], chunkSize: Int, _ body: (T) -> U) -> [U] {
    let n = items.count
    if n == 0 { return [] }
    if n == 1 { return [body(items[0])] }

    let results = UnsafeMutablePointer<U?>.allocate(capacity: n)
    results.initialize(repeating: nil, count: n)
    defer {
        results.deinitialize(count: n)
        results.deallocate()
    }

    let nextIdx = OSAllocatedUnfairLock(initialState: 0)
    let workers = min(ProcessInfo.processInfo.activeProcessorCount, max(1, (n + chunkSize - 1) / chunkSize))
    DispatchQueue.concurrentPerform(iterations: workers) { _ in
        while true {
            let start = nextIdx.withLock { cur -> Int in
                let s = cur
                cur = min(cur + chunkSize, n)
                return s
            }
            if start >= n { break }
            let end = min(start + chunkSize, n)
            for i in start..<end {
                results[i] = body(items[i])
            }
        }
    }

    var out: [U] = []
    out.reserveCapacity(n)
    for i in 0..<n { out.append(results[i]!) }
    return out
}
