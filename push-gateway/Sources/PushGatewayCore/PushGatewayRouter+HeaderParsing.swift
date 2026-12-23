//
// PushGatewayRouter+HeaderParsing.swift
// PushGatewayCore
//
// Strict RFC 9110 / HTTP/1.1 request-line and header-block parser.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation

extension PushGatewayRouter {
    internal enum HeaderParseError: Error, Equatable, Sendable {
        case malformed
        case unsupportedHTTPVersion
    }

    private static func isHTTPTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, // 0-9
             0x41...0x5A, // A-Z
             0x61...0x7A, // a-z
             0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, // ! # $ % & ' * +
             0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:       // - . ^ _ ` | ~
            return true
        default:
            return false
        }
    }

    private static func isAllowedHeaderValueByte(_ byte: UInt8) -> Bool {
        // RFC 9110 §5.5: HTAB (0x09), SP (0x20), VCHAR (0x21..0x7E), obs-text (0x80..0xFF).
        byte == 0x09 || (byte >= 0x20 && byte != 0x7F)
    }

    private static func isSyntacticHTTPVersion(_ version: String) -> Bool {
        let bytes = Array(version.utf8)
        // "HTTP/" DIGIT ("." DIGIT)?
        guard bytes.count == 6 || bytes.count == 8,
              bytes[0] == 0x48, bytes[1] == 0x54, bytes[2] == 0x54, bytes[3] == 0x50, bytes[4] == 0x2F,
              bytes[5] >= 0x30 && bytes[5] <= 0x39 else {
            return false
        }
        if bytes.count == 6 {
            return true
        }
        return bytes[6] == 0x2E && bytes[7] >= 0x30 && bytes[7] <= 0x39
    }

    private static func splitStrictCRLF(_ text: String) -> [String]? {
        let bytes = Array(text.utf8)
        var lines: [String] = []
        var start = 0
        var idx = 0
        while idx < bytes.count {
            let byte = bytes[idx]
            if byte == 0x0D {
                guard idx + 1 < bytes.count, bytes[idx + 1] == 0x0A else {
                    return nil
                }
                guard let line = String(bytes: bytes[start..<idx], encoding: .utf8) else {
                    return nil
                }
                lines.append(line)
                idx += 2
                start = idx
            } else if byte == 0x0A {
                return nil
            } else {
                idx += 1
            }
        }
        guard let tail = String(bytes: bytes[start..<bytes.count], encoding: .utf8) else {
            return nil
        }
        lines.append(tail)
        return lines
    }

    private static func trimOWS(_ substring: Substring) -> String {
        let bytes = Array(substring.utf8)
        var low = 0
        var high = bytes.count
        while low < high && (bytes[low] == 0x20 || bytes[low] == 0x09) {
            low += 1
        }
        while high > low && (bytes[high - 1] == 0x20 || bytes[high - 1] == 0x09) {
            high -= 1
        }
        return String(bytes: bytes[low..<high], encoding: .utf8) ?? ""
    }

    /// Validates raw HTTP/1.1 headers against RFC 9112 request-smuggling and header-ambiguity vectors:
    /// - Enforces strict CRLF framing (rejecting bare CR or LF).
    /// - Enforces an exact 3-token RFC 9112 request-line (`METHOD SP TARGET SP HTTP/1.0|HTTP/1.1`).
    /// - Rejects obs-fold and any whitespace around header field names (RFC 9112 §5.1).
    /// - Rejects any `Transfer-Encoding` header (chunked smuggling / TE.CL desync).
    /// - Rejects duplicate `Host`, `Authorization`, `X-Cluster-Auth`, or `Fly-Client-IP` headers.
    public static func validateRawHeaderText(_ headerText: String) -> Bool {
        parseHeaderBlock(headerText) != nil
    }

    /// Parses and validates an HTTP/1.x header block per RFC 9112 in a single pass.
    internal static func parseHeaderBlockResult(_ headerText: String) -> Result<ParsedHeaderBlock, HeaderParseError> {
        guard let lines = splitStrictCRLF(headerText),
              let requestLine = lines.first,
              !requestLine.isEmpty,
              requestLine.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
            return .failure(.malformed)
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            return .failure(.malformed)
        }
        let method = String(parts[0])
        let fullTarget = String(parts[1])
        let version = String(parts[2])
        guard !method.isEmpty,
              method.utf8.allSatisfy(isHTTPTokenByte),
              !fullTarget.isEmpty,
              fullTarget.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            return .failure(.malformed)
        }
        if version != "HTTP/1.1" && version != "HTTP/1.0" {
            if isSyntacticHTTPVersion(version) {
                return .failure(.unsupportedHTTPVersion)
            }
            return .failure(.malformed)
        }

        let targetPieces = fullTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = targetPieces.first.map(String.init) ?? fullTarget
        let query: String? = targetPieces.count > 1 ? String(targetPieces[1]) : nil

        var headers: [String: String] = [:]
        var hostCount = 0
        var authCount = 0
        var clusterAuthCount = 0
        var flyClientIPCount = 0
        var parsedContentLength: Int?

        for line in lines.dropFirst() {
            guard !line.isEmpty else { return .failure(.malformed) }
            guard let colon = line.firstIndex(of: ":") else { return .failure(.malformed) }
            let rawName = line[..<colon]
            // RFC 9112 §5.1: reject obs-fold and any whitespace around field-name.
            guard !rawName.isEmpty, rawName.utf8.allSatisfy(isHTTPTokenByte) else {
                return .failure(.malformed)
            }
            let rawValue = line[line.index(after: colon)...]
            guard rawValue.utf8.allSatisfy(isAllowedHeaderValueByte) else {
                return .failure(.malformed)
            }
            let name = String(rawName).lowercased()
            let value = trimOWS(rawValue)
            switch name {
            case "transfer-encoding":
                return .failure(.malformed)
            case "host":
                hostCount += 1
                if hostCount > 1 { return .failure(.malformed) }
            case "authorization":
                authCount += 1
                if authCount > 1 { return .failure(.malformed) }
            case ClusterAuth.headerName:
                clusterAuthCount += 1
                if clusterAuthCount > 1 { return .failure(.malformed) }
            case "fly-client-ip":
                flyClientIPCount += 1
                if flyClientIPCount > 1 { return .failure(.malformed) }
            case "content-length":
                guard !value.isEmpty,
                      value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      let val = Int(value),
                      val >= 0 else {
                    return .failure(.malformed)
                }
                if let existing = parsedContentLength, existing != val {
                    return .failure(.malformed)
                }
                parsedContentLength = val
            default:
                break
            }
            headers[name] = value
        }

        return .success(ParsedHeaderBlock(
            method: method,
            path: path,
            query: query,
            headers: headers,
            contentLength: parsedContentLength
        ))
    }

    /// Parses and validates an HTTP/1.1 header block in a single pass (used by both
    /// `POSIXHTTPServer.readHTTPRequest` and `parseHTTPRequest`).
    internal static func parseHeaderBlock(_ headerText: String) -> ParsedHeaderBlock? {
        if case .success(let parsed) = parseHeaderBlockResult(headerText) {
            return parsed
        }
        return nil
    }

    /// Parses a raw HTTP/1.1 request buffer.
    public static func parseHTTPRequest(_ raw: Data, remoteAddress: String? = nil) -> HTTPRequest? {
        guard let headerRange = raw.range(of: Data("\r\n\r\n".utf8)),
              let headerString = String(data: raw[..<headerRange.lowerBound], encoding: .utf8),
              let parsed = parseHeaderBlock(headerString) else {
            return nil
        }

        let body = Data(raw[headerRange.upperBound...])
        return HTTPRequest(
            method: parsed.method,
            path: parsed.path,
            headers: parsed.headers,
            body: body,
            remoteAddress: remoteAddress,
            query: parsed.query
        )
    }
}
