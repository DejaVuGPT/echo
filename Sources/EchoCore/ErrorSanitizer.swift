import Foundation

/// Reduce upstream errors before they can reach a log, menu, or history entry.
package enum ErrorSanitizer {
    package static func endpointSummary(_ rawURL: String) -> String {
        guard var parts = URLComponents(string: rawURL, encodingInvalidCharacters: false),
              parts.scheme != nil, let host = parts.host, !host.isEmpty, parts.url != nil else {
            return "无效地址"
        }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.string ?? "无效地址"
    }

    private static let fallback = "上游服务未提供可显示的错误摘要"

    static func httpSummary(_ body: String, apiKey: String = "", transcript: String = "") -> String {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary: String
        if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            let fields = json["error"] as? [String: Any] ?? json
            summary = ["type", "code", "message"].compactMap { key -> String? in
                if let value = fields[key] as? String { return value }
                return (fields[key] as? NSNumber)?.stringValue
            }.joined(separator: " · ")
        } else {
            // Never preview a truncated JSON object, HTML page, or long unstructured response.
            guard text.count <= 120, !text.hasPrefix("{"), !text.hasPrefix("["), !text.hasPrefix("<") else {
                return fallback
            }
            summary = text
        }
        let safe = transcript.isEmpty ? summary : summary.replacingOccurrences(of: transcript, with: "***")
        return redact(safe, apiKey: apiKey)
    }

    static func redact(_ message: String, apiKey: String = "") -> String {
        var text = message
        for pattern in [
            #"(?i)bearer\s+["']?[^\s,;"']+"#,
            #"(?i)sk-[a-z0-9_./+=-]+"#,
            #"(?i)(api[ _-]?key|(?:access[_-]?)?token|authorization|password)\b["']?\s*[:=]\s*["']?[^\s,;"']+"#,
            #"(?i)(?:https?|wss?)://[^/\s@]+@"#
        ] {
            text = text.replacingOccurrences(of: pattern, with: "***", options: .regularExpression)
        }
        if !apiKey.isEmpty { text = text.replacingOccurrences(of: apiKey, with: "***") }
        if let fence = text.range(of: "<transcript", options: .caseInsensitive) {
            text.removeSubrange(fence.lowerBound...)
        }
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty else { return fallback }
        return clean.count > 120 ? String(clean.prefix(119)) + "…" : clean
    }
}
