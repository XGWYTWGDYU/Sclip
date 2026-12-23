// Site rules for the link cleaner: an observable store of built-in and custom rules.
import Foundation
import Combine

struct FixRule: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var isEnabled: Bool
    var isBuiltIn: Bool
    var triggerContains: String
    var resolveBeforeMatching: Bool
    var matchRegex: String
    var replacementTemplate: String

    var triggerList: [String] {
        triggerContains
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }
}

enum RuleLibrary {
    static let builtIn: [FixRule] = [
        FixRule(
            id: "tiktok-short",
            name: "TikTok Short Link",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "vt.tiktok.com, vm.tiktok.com",
            resolveBeforeMatching: true,
            matchRegex: #"https?://(?:www\.)?tiktok\.com/@[^/?#]+/video/\d+"#,
            replacementTemplate: ""
        ),
        FixRule(
            id: "tiktok-video",
            name: "TikTok Video",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "tiktok.com",
            resolveBeforeMatching: false,
            matchRegex: #"https?://(?:www\.)?tiktok\.com/@[^/?#]+/video/\d+"#,
            replacementTemplate: ""
        ),
        FixRule(
            id: "douyin-short",
            name: "Douyin Short Link",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "v.douyin.com",
            resolveBeforeMatching: true,
            matchRegex: #"https?://(?:www\.)?(?:iesdouyin|douyin)\.com/(?:share/)?(?:video|user)/[A-Za-z0-9_-]+"#,
            replacementTemplate: ""
        ),
        FixRule(
            id: "threads-post",
            name: "Threads Post",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "threads.com",
            resolveBeforeMatching: false,
            matchRegex: #"https?://(?:www\.)?threads\.com/@[^/]+/post/[^?#]+"#,
            replacementTemplate: ""
        ),
        FixRule(
            id: "instagram-reel",
            name: "Instagram Reel",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "instagram.com",
            resolveBeforeMatching: false,
            matchRegex: #"https?://(?:www\.)?instagram\.com/reel/[A-Za-z0-9_-]+"#,
            replacementTemplate: ""
        ),
        FixRule(
            id: "x-twitter",
            name: "X / Twitter",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "x.com, twitter.com",
            resolveBeforeMatching: false,
            matchRegex: #"https?://(?:www\.)?(?:x|twitter)\.com/([^/]+)/status/(\d+)"#,
            replacementTemplate: "https://fxtwitter.com/$1/status/$2"
        ),
        FixRule(
            id: "bilibili-short",
            name: "Bilibili Short Link",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "b23.tv",
            resolveBeforeMatching: true,
            matchRegex: #"https?://(?:www\.)?bilibili\.com/video/(?:BV[A-Za-z0-9]+|av\d+)"#,
            replacementTemplate: ""
        ),
        FixRule(
            id: "bilibili-live",
            name: "Bilibili Live",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "live.bilibili.com",
            resolveBeforeMatching: false,
            matchRegex: #"https?://live\.bilibili\.com/\d+"#,
            replacementTemplate: ""
        ),
        FixRule(
            id: "bilibili-short-live",
            name: "Bilibili Short Live",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "b23.tv",
            resolveBeforeMatching: true,
            matchRegex: #"https?://live\.bilibili\.com/\d+"#,
            replacementTemplate: ""
        ),
        FixRule(
            id: "bilibili-mall",
            name: "Bilibili Mall",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "mall.bilibili.com",
            resolveBeforeMatching: false,
            matchRegex: #"itemsId=(\d+)"#,
            replacementTemplate: "https://mall.bilibili.com/detail.html?itemsId=$1"
        ),
        FixRule(
            id: "bilibili-short-mall",
            name: "Bilibili Short Mall",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "b23.tv",
            resolveBeforeMatching: true,
            matchRegex: #"itemsId=(\d+)"#,
            replacementTemplate: "https://mall.bilibili.com/detail.html?itemsId=$1"
        ),
        FixRule(
            id: "netease-artist",
            name: "NetEase Artist",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "music.163.com/artist",
            resolveBeforeMatching: false,
            matchRegex: #"id=(\d+)"#,
            replacementTemplate: "https://music.163.com/artist?id=$1"
        ),
        FixRule(
            id: "netease-user",
            name: "NetEase User",
            isEnabled: true,
            isBuiltIn: true,
            triggerContains: "music.163.com/user",
            resolveBeforeMatching: false,
            matchRegex: #"id=(\d+)"#,
            replacementTemplate: "https://music.163.com/user?id=$1"
        )
    ]
}


@MainActor
final class RuleStore: ObservableObject {
    static let shared = RuleStore()
    private let defaults = UserDefaults.standard
    private let statesKey = "linkRules.builtInStates"
    private let overridesKey = "linkRules.builtInOverrides"
    private let customKey = "linkRules.custom"
    @Published private(set) var rules: [FixRule] = []

    init() { reload() }

    private func reload() {
        var builtIns = RuleLibrary.builtIn
        let states = defaults.dictionary(forKey: statesKey) as? [String: Bool] ?? [:]
        let overrides = decode(overridesKey)
        for index in builtIns.indices {
            if let override = overrides.first(where: { $0.id == builtIns[index].id }) { builtIns[index] = override; builtIns[index].isBuiltIn = true }
            if let state = states[builtIns[index].id] { builtIns[index].isEnabled = state }
        }
        rules = builtIns + decode(customKey)
    }

    private func decode(_ key: String) -> [FixRule] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([FixRule].self, from: $0) } ?? []
    }
    private func encode(_ rules: [FixRule], _ key: String) {
        if let data = try? JSONEncoder().encode(rules) { defaults.set(data, forKey: key) }
    }

    func setEnabled(_ enabled: Bool, for rule: FixRule) {
        if rule.isBuiltIn {
            var states = defaults.dictionary(forKey: statesKey) as? [String: Bool] ?? [:]
            states[rule.id] = enabled
            defaults.set(states, forKey: statesKey)
        } else {
            var custom = decode(customKey)
            if let index = custom.firstIndex(where: { $0.id == rule.id }) { custom[index].isEnabled = enabled }
            encode(custom, customKey)
        }
        reload()
    }

    func save(_ rule: FixRule) {
        if rule.isBuiltIn {
            var overrides = decode(overridesKey).filter { $0.id != rule.id }
            overrides.append(rule)
            encode(overrides, overridesKey)
        } else {
            var custom = decode(customKey)
            if let index = custom.firstIndex(where: { $0.id == rule.id }) { custom[index] = rule } else { custom.append(rule) }
            encode(custom, customKey)
        }
        reload()
    }

    func delete(_ rule: FixRule) {
        guard !rule.isBuiltIn else { return }
        encode(decode(customKey).filter { $0.id != rule.id }, customKey)
        reload()
    }

    func resetBuiltIns() {
        defaults.removeObject(forKey: statesKey)
        defaults.removeObject(forKey: overridesKey)
        reload()
    }
}
