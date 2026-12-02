import Foundation

/// PEM (RFC 7468) encoding and splitting (#0147). An ACME CA returns the certificate chain as
/// concatenated `CERTIFICATE` blocks, leaf first (RFC 8555 §7.4.2).
public enum PEM {
    /// One decoded block.
    public struct Block: Sendable, Hashable {
        public var label: String
        public var der: [UInt8]

        public init(label: String, der: [UInt8]) {
            self.label = label
            self.der = der
        }
    }

    /// Encodes DER as a PEM block with 64-character lines.
    public static func encode(label: String, der: [UInt8]) -> String {
        let base64 = Data(der).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
    }

    /// Every block in `text`, in order. Text between blocks (comments, explanatory lines) is
    /// ignored. A block whose END label differs or whose body is not base64 is an error.
    public static func decodeAll(_ text: String) throws(DERError) -> [Block] {
        var blocks: [Block] = []
        var label: String?
        var body = ""
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let current = label {
                if line.hasPrefix("-----END "), line.hasSuffix("-----") {
                    let end = String(line.dropFirst(9).dropLast(5))
                    guard end == current else { throw DERError("PEM END \(end) does not match BEGIN \(current)") }
                    guard let data = Data(base64Encoded: body) else { throw DERError("PEM \(current) body is not base64") }
                    blocks.append(Block(label: current, der: [UInt8](data)))
                    label = nil
                    body = ""
                } else {
                    body += line
                }
            } else if line.hasPrefix("-----BEGIN "), line.hasSuffix("-----") {
                label = String(line.dropFirst(11).dropLast(5))
            }
        }
        if let label { throw DERError("PEM \(label) has no END line") }
        return blocks
    }

    /// The DER certificates of a PEM chain, leaf first.
    public static func certificates(in text: String) throws(DERError) -> [[UInt8]] {
        try decodeAll(text).filter { $0.label == "CERTIFICATE" }.map(\.der)
    }
}
