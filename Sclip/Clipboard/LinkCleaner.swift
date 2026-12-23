import Foundation

/// Rewrites links in clipboard text: the site rules first (canonical URLs, short-link expansion),
/// then generic removal of tracking query parameters. Returns nil when nothing changes.
@MainActor
final class LinkCleaner {
    private let detector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    func clean(_ text: String, trackingParameters: [String]) async -> String? {
        let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return nil }
        var replacements: [(Range<String.Index>, String)] = []
        for match in matches {
            guard let range = Range(match.range, in: text), let url = match.url else { continue }
            let original = String(text[range])
            // Only rewrite links that were written as full URLs.
            guard original.lowercased().hasPrefix("http://") || original.lowercased().hasPrefix("https://") else { continue }
            var result = await applyRules(to: url, visible: original) ?? original
            result = Self.stripTracking(result, parameters: trackingParameters)
            if result != original { replacements.append((range, result)) }
            if Task.isCancelled { return nil }
        }
        guard !replacements.isEmpty else { return nil }
        var output = text
        for (range, value) in replacements.reversed() { output.replaceSubrange(range, with: value) }
        return output
    }

    private func applyRules(to url: URL, visible: String) async -> String? {
        let lowered = visible.lowercased()
        for rule in RuleStore.shared.rules where rule.isEnabled {
            let triggers = rule.triggerList
            guard triggers.isEmpty || triggers.contains(where: lowered.contains) else { continue }
            var target = url
            if rule.resolveBeforeMatching {
                guard let expanded = await resolve(url) else { continue }
                target = expanded
            }
            if let fixed = Self.apply(rule, to: target.absoluteString) { return fixed }
        }
        return nil
    }

    private func resolve(_ url: URL) async -> URL? {
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await session.data(for: request) else { return nil }
        return response.url
    }

    static func apply(_ rule: FixRule, to source: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: rule.matchRegex),
              let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let matched = Range(match.range, in: source) else { return nil }
        let matchedText = String(source[matched])
        guard !rule.replacementTemplate.isEmpty else { return matchedText }
        var output = rule.replacementTemplate.replacingOccurrences(of: "$0", with: matchedText)
        if match.numberOfRanges > 1 {
            for index in (1..<match.numberOfRanges).reversed() {
                guard let range = Range(match.range(at: index), in: source) else { continue }
                output = output.replacingOccurrences(of: "$\(index)", with: String(source[range]))
            }
        }
        return output
    }

    /// Removes query items whose names match the list. `utm_*` style prefixes are supported.
    static func stripTracking(_ link: String, parameters: [String]) -> String {
        guard var components = URLComponents(string: link), let items = components.queryItems, !items.isEmpty else { return link }
        let patterns = parameters.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        let kept = items.filter { item in
            let name = item.name.lowercased()
            return !patterns.contains { pattern in
                pattern.hasSuffix("*") ? name.hasPrefix(String(pattern.dropLast())) : name == pattern
            }
        }
        guard kept.count != items.count else { return link }
        components.queryItems = kept.isEmpty ? nil : kept
        return components.string ?? link
    }
}
