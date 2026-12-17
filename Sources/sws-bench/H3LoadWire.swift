/// The HTTP/3 bytes the `h3load` client (#0218) sends and reads, without QPACK's dynamic table
/// or Huffman encoding: enough for one GET per stream and the response's status and body size.
/// Plain Swift, so it compiles (and is tested) in every build.
enum H3LoadWire {
    /// The client's control stream: stream type 0x00 and an empty SETTINGS frame (RFC 9114
    /// §6.2.1, §7.2.4). QPACK's dynamic table stays off (capacity 0 is the default).
    static let controlStream: [UInt8] = [0x00, 0x04, 0x00]

    /// A HEADERS frame for `GET path` with `authority`, ending the request (sent with FIN).
    static func request(authority: String, path: String) -> [UInt8] {
        var block: [UInt8] = [0x00, 0x00]          // Required Insert Count 0, Delta Base 0
        block.append(0xC0 | 17)                     // :method GET (static 17)
        block.append(0xC0 | 23)                     // :scheme https (static 23)
        literal(nameIndex: 0, value: Array(authority.utf8), into: &block)   // :authority
        if path == "/" {
            block.append(0xC0 | 1)                  // :path / (static 1)
        } else {
            literal(nameIndex: 1, value: Array(path.utf8), into: &block)
        }
        block.append(0xC0 | 29)                     // accept: */* (static 29)
        var frame: [UInt8] = []
        appendVarint(0x01, to: &frame)
        appendVarint(UInt64(block.count), to: &frame)
        return frame + block
    }

    /// A field line with a static name reference and a literal value (RFC 9204 §4.5.4).
    private static func literal(nameIndex: Int, value: [UInt8], into block: inout [UInt8]) {
        appendPrefixInteger(nameIndex, prefixBits: 4, pattern: 0x50, to: &block)
        appendPrefixInteger(value.count, prefixBits: 7, pattern: 0x00, to: &block)
        block += value
    }

    static func appendPrefixInteger(_ value: Int, prefixBits: Int, pattern: UInt8, to out: inout [UInt8]) {
        let limit = (1 << prefixBits) - 1
        if value < limit {
            out.append(pattern | UInt8(value))
            return
        }
        out.append(pattern | UInt8(limit))
        var rest = value - limit
        while rest >= 128 {
            out.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        }
        out.append(UInt8(rest))
    }

    static func appendVarint(_ value: UInt64, to out: inout [UInt8]) {
        switch value {
        case ..<64: out.append(UInt8(value))
        case ..<16_384: out += [0x40 | UInt8(value >> 8), UInt8(value & 0xFF)]
        case ..<1_073_741_824:
            out += [0x80 | UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
        default:
            out.append(0xC0 | UInt8(value >> 56))
            for shift in stride(from: 48, through: 0, by: -8) { out.append(UInt8((value >> UInt64(shift)) & 0xFF)) }
        }
    }

    /// QPACK static table entries that carry a `:status` (RFC 9204 Appendix A): index → status.
    static func staticStatus(_ index: Int) -> Int {
        switch index {
        case 24: 103
        case 25: 200
        case 26: 304
        case 27: 404
        case 28: 503
        case 63: 100
        case 64: 204
        case 65: 206
        case 66: 302
        case 67: 400
        case 68: 403
        case 69: 421
        case 70: 425
        case 71: 500
        default: 0
        }
    }

    /// The status from the start of a HEADERS frame's field section (pseudo-headers come
    /// first, RFC 9114 §4.3), or 0 when it isn't one of the encodings a server without a
    /// dynamic table uses.
    static func status(fromFieldSection bytes: UnsafeBufferPointer<UInt8>) -> Int {
        // Required Insert Count and Delta Base: 0 and 0 without a dynamic table.
        guard bytes.count >= 3, bytes[0] == 0, bytes[1] & 0x7F != 0x7F else { return 0 }
        let first = bytes[2]
        if first & 0xC0 == 0xC0 {                   // indexed field line, static table
            var index = Int(first & 0x3F)
            if index == 0x3F {
                guard bytes.count >= 4, bytes[3] < 0x80 else { return 0 }
                index += Int(bytes[3])
            }
            return staticStatus(index)
        }
        if first & 0xD0 == 0x50 {                   // literal, static name reference
            var index = Int(first & 0x0F)
            var at = 3
            if index == 0x0F {
                guard bytes.count >= 4, bytes[3] < 0x80 else { return 0 }
                index += Int(bytes[3])
                at = 4
            }
            guard staticStatus(index) != 0, at < bytes.count else { return 0 }
            let huffman = bytes[at] & 0x80 != 0
            let length = Int(bytes[at] & 0x7F)
            at += 1
            guard length > 0, at + length <= bytes.count else { return 0 }
            let value = UnsafeBufferPointer(rebasing: bytes[at..<at + length])
            return huffman ? huffmanDigits(value) : asciiDigits(value)
        }
        return 0
    }

    private static func asciiDigits(_ value: UnsafeBufferPointer<UInt8>) -> Int {
        var result = 0
        for byte in value {
            guard byte >= 0x30, byte <= 0x39 else { return 0 }
            result = result * 10 + Int(byte - 0x30)
        }
        return result
    }

    /// Decodes a Huffman-coded (RFC 7541 Appendix B) string of decimal digits: '0'–'2' are
    /// 00000–00010, '3'–'9' are 011001–011111; the padding is all ones.
    private static func huffmanDigits(_ value: UnsafeBufferPointer<UInt8>) -> Int {
        var bits: UInt64 = 0
        var count = 0
        var result = 0
        var digits = 0
        for byte in value {
            bits = (bits << 8) | UInt64(byte)
            count += 8
            while count >= 5 {
                let five = Int((bits >> UInt64(count - 5)) & 0x1F)
                if five <= 2 {
                    result = result * 10 + five
                    count -= 5
                } else if count >= 6 {
                    let six = Int((bits >> UInt64(count - 6)) & 0x3F)
                    guard six >= 0x19, six <= 0x1F else { break }
                    result = result * 10 + (six - 0x19 + 3)
                    count -= 6
                } else {
                    break
                }
                digits += 1
            }
            if digits > 3 { return 0 }
        }
        return digits == 3 ? result : 0
    }
}

/// Frames one response on a request stream, fed in pieces as they arrive: the status from its
/// HEADERS frame and the DATA payload size. Allocation-free.
struct H3ResponseParser {
    private enum State { case type, length, payload }
    private var state = State.type
    private var varint: UInt64 = 0
    private var varintLeft = 0
    private var frameType: UInt64 = 0
    private var remaining: UInt64 = 0
    /// The start of the first HEADERS frame's field section (enough for the `:status` line). The
    /// status stays 0 when it is encoded some other way (a dynamic-table reference).
    private var head: (UInt64, UInt64) = (0, 0)
    private var headCount = 0
    private var headWanted = 0
    private(set) var status = 0
    private(set) var bodyBytes = 0
    /// `h3load --verify` (#0227): the body every response must have; `mismatch` once a DATA
    /// byte differs from it (or the body runs past it).
    var expected: UnsafeBufferPointer<UInt8>?
    private(set) var mismatch = false

    mutating func reset() {
        let expected = self.expected
        self = H3ResponseParser()
        self.expected = expected
    }

    mutating func consume(_ data: UnsafePointer<UInt8>, count: Int) {
        var at = 0
        while at < count {
            switch state {
            case .type, .length:
                let byte = data[at]
                at += 1
                if varintLeft == 0 {
                    varintLeft = (1 << Int(byte >> 6)) - 1
                    varint = UInt64(byte & 0x3F)
                } else {
                    varint = (varint << 8) | UInt64(byte)
                    varintLeft -= 1
                }
                guard varintLeft == 0 else { continue }
                if state == .type {
                    frameType = varint
                    state = .length
                } else {
                    remaining = varint
                    state = .payload
                    if frameType == 0x01 && status == 0 {
                        headWanted = Int(min(remaining, 16))
                        headCount = 0
                    }
                    if remaining == 0 { finishFrame() }
                }
            case .payload:
                let take = Int(min(UInt64(count - at), remaining))
                if frameType == 0x00 {
                    if let expected, !mismatch {
                        if bodyBytes + take > expected.count {
                            mismatch = true
                        } else {
                            for offset in 0..<take where expected[bodyBytes + offset] != data[at + offset] {
                                mismatch = true
                                break
                            }
                        }
                    }
                    bodyBytes += take
                } else if frameType == 0x01 && headCount < headWanted {
                    let copy = min(take, headWanted - headCount)
                    for offset in 0..<copy { storeHead(data[at + offset]) }
                }
                at += take
                remaining -= UInt64(take)
                if remaining == 0 { finishFrame() }
            }
        }
    }

    private mutating func storeHead(_ byte: UInt8) {
        let shift = UInt64((headCount & 7) * 8)
        if headCount < 8 { head.0 |= UInt64(byte) << shift } else { head.1 |= UInt64(byte) << shift }
        headCount += 1
    }

    private mutating func finishFrame() {
        if frameType == 0x01 && status == 0 && headWanted > 0 {
            var copy = head
            let count = headCount
            status = withUnsafeBytes(of: &copy) { raw in
                H3LoadWire.status(fromFieldSection: UnsafeBufferPointer(rebasing: raw.bindMemory(to: UInt8.self)[0..<count]))
            }
            headWanted = 0
            head = (0, 0)
        }
        state = .type
    }
}
