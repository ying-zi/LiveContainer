//
//  LCAltStoreSourcesView.swift
//  LiveContainerSwiftUI
//
//  Created by Stephen B on 2025/2/15.
//
//  Source compatibility layer:
//  - AltStore / SideStore JSON (nested `versions` and legacy flat entries)
//  - ESign / 轻松签 / 全能签 JSON (flat entries, string numbers, lock/Lanzou flags)
//  - Generic JSON files, pasted JSON and local JSON imports
//  - GitHub repository / Releases pages, resolved through the Releases API
//

import Foundation
import SwiftUI
import UIKit
import CryptoKit
import UniformTypeIdentifiers

struct AltStoreSourceAppVersion: Identifiable, Hashable {
    let id = UUID()
    let version: String
    let buildVersion: String?
    let releaseDate: Date?
    let localizedDescription: String?
    let downloadURL: URL
    let size: Int64?
    let minimumOSVersion: String?
    let sha256: String?
    let isLocked: Bool
    /// False for locked/info entries the source lists without a
    /// download link (e.g. a 联系客服 entry carrying account status
    /// in its description). Such entries stay visible; their button
    /// opens the unlock/detail flow instead of installing.
    let hasDownloadURL: Bool
    let isLanZouCloud: Bool
    let isPrerelease: Bool

    var isDirectlyInstallable: Bool {
        nonInstallableReason == nil
    }

    /// Why this entry cannot be installed directly, if it cannot.
    /// ESign-style sources mix in web/bookmark pseudo-entries
    /// (e.g. `nsk-sign://web?url=...`), .deb/.dylib downloads and
    /// cloud-drive links alongside real IPA direct links.
    var nonInstallableReason: String? {
        if !hasDownloadURL { return "lc.sources.unlock".loc }
        let scheme = downloadURL.scheme?.lowercased() ?? ""
        if scheme != "http" && scheme != "https" {
            return "非直链条目"
        }
        let pathExtension = downloadURL.pathExtension.lowercased()
        if ["deb", "dylib", "plist"].contains(pathExtension) {
            return "非 IPA 文件"
        }
        if isLanZouCloud { return "网盘链接" }
        let host = downloadURL.host?.lowercased() ?? ""
        let blockedHosts = ["lanzou", "lanzoui", "lanzoux", "lanzn", "pan.baidu.com", "aliyundrive.com", "alipan.com", "123pan.com", "quark.cn"]
        if blockedHosts.contains(where: { host.contains($0) }) { return "网盘链接" }
        return nil
    }
}

struct AltStoreSourceApp: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let bundleIdentifier: String
    let developerName: String?
    let subtitle: String?
    let description: String?
    let iconURL: URL?
    let tintColor: Color?
    let screenshots: [URL]
    let versions: [AltStoreSourceAppVersion]
    let latestVersion: AltStoreSourceAppVersion?
    let isBeta: Bool
}

struct AltStoreSource: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let identifier: String?
    let subtitle: String?
    let description: String?
    let iconURL: URL?
    let headerURL: URL?
    let tintColor: Color?
    let website: URL?
    let unlockURL: URL?
    let payURL: URL?
    let apps: [AltStoreSourceApp]
}

@MainActor
final class AltStoreSourcesViewModel: ObservableObject {
    struct SourceItem: Identifiable, Hashable {
        let id: URL
        let url: URL
        var source: AltStoreSource?
        var isLoading: Bool
        var error: String?
        var passUDID: Bool

        init(url: URL, isLoading: Bool = false, source: AltStoreSource? = nil, error: String? = nil, passUDID: Bool = false) {
            self.url = url
            self.id = url
            self.isLoading = isLoading
            self.source = source
            self.error = error
            self.passUDID = passUDID
        }

        var displayName: String {
            if let source { return source.name }
            if url.isFileURL { return url.deletingPathExtension().lastPathComponent }
            if let host = url.host, !host.isEmpty { return host }
            return url.absoluteString
        }

        var primaryIconURL: URL? {
            if let icon = source?.iconURL { return icon }
            return source?.apps.first(where: { $0.iconURL != nil })?.iconURL
        }
    }

    @Published private(set) var sources: [SourceItem] = []
    @Published var isRefreshingAll = false
    private let defaultsKey = "LCAltStoreSourceURLs"
    private let udidFlagsKey = "LCAltStoreSourceUDIDFlags"
    private let unlockCodesKey = "LCAltStoreSourceUnlockCodes"
    private let cacheDirectoryName = "AltStoreSourceCache"
    private var hasLoadedSources = false

    func loadSourcesIfNeeded() {
        guard !hasLoadedSources else { return }
        hasLoadedSources = true
        loadStoredSources()
        Task { await refreshAllSources() }
    }

    func addSource(from rawValue: String, passUDID: Bool = false) async -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "软件源地址无效" }

        if trimmed.lowercased().hasPrefix("source[") {
            return "暂不支持加密的 source[...] 分享码，请改用软件源地址或 JSON 文件"
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return await addImportedSource(data: Data(trimmed.utf8), suggestedName: "粘贴的软件源", passUDID: passUDID)
        }
        guard let normalizedURL = normalizeSourceURL(from: trimmed) else {
            return "软件源地址无效"
        }
        if sources.contains(where: { $0.url == normalizedURL }) {
            return "这个软件源已经添加过了"
        }
        sources.append(SourceItem(url: normalizedURL, isLoading: true, passUDID: passUDID))
        persistSources()
        await refreshSource(url: normalizedURL)
        return nil
    }

    func addImportedSource(data: Data, suggestedName: String, passUDID: Bool = false) async -> String? {
        do {
            // Validate before saving so a bad paste/file does not become a dead source.
            _ = try AltStoreSourceLoader.decode(from: data, baseURL: URL(fileURLWithPath: "/"))
            let directory = try importedSourcesDirectory()
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let safeName = suggestedName
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined(separator: "-")
            let fileName = "\(safeName.isEmpty ? "source" : safeName)-\(String(digest.prefix(12))).json"
            let fileURL = directory.appendingPathComponent(fileName)
            if sources.contains(where: { $0.url == fileURL }) {
                return "这个软件源已经添加过了"
            }
            try data.write(to: fileURL, options: .atomic)
            sources.append(SourceItem(url: fileURL, isLoading: true, passUDID: passUDID))
            persistSources()
            await refreshSource(url: fileURL)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func removeSource(_ item: SourceItem) {
        sources.removeAll { $0.id == item.id }
        persistSources()
        removeCache(for: item.url)
        if item.url.isFileURL, item.url.path.contains("/ImportedSources/") {
            try? FileManager.default.removeItem(at: item.url)
        }
    }

    func setPassUDID(_ passUDID: Bool, for item: SourceItem) {
        guard let index = sources.firstIndex(where: { $0.url == item.url }) else { return }
        sources[index].passUDID = passUDID
        persistSources()
        Task { await refreshSource(url: item.url) }
    }

    func unlockCode(for item: SourceItem) -> String {
        let codes = UserDefaults.standard.dictionary(forKey: unlockCodesKey) as? [String: String] ?? [:]
        return codes[item.url.absoluteString] ?? ""
    }

    func setUnlockCode(_ code: String, for item: SourceItem) {
        var codes = UserDefaults.standard.dictionary(forKey: unlockCodesKey) as? [String: String] ?? [:]
        if code.isEmpty {
            codes.removeValue(forKey: item.url.absoluteString)
        } else {
            codes[item.url.absoluteString] = code
        }
        UserDefaults.standard.set(codes, forKey: unlockCodesKey)
    }

    func refreshSource(_ item: SourceItem) async {
        await refreshSource(url: item.url)
    }

    func refreshAllSources() async {
        guard !sources.isEmpty else { return }
        isRefreshingAll = true
        for url in sources.map({ $0.url }) {
            await refreshSource(url: url)
        }
        isRefreshingAll = false
    }

    private func refreshSource(url: URL) async {
        guard let index = sources.firstIndex(where: { $0.url == url }) else { return }
        sources[index].isLoading = true
        sources[index].error = nil
        let previousData = cachedData(for: url)
        do {
            let (source, data) = try await AltStoreSourceLoader.load(from: url, passUDID: sources[index].passUDID)
            guard let sourceIndex = sources.firstIndex(where: { $0.url == url }) else { return }
            sources[sourceIndex].source = source
            sources[sourceIndex].isLoading = false
            if previousData != data {
                storeCache(data, for: url)
            }
        } catch {
            if let sourceIndex = sources.firstIndex(where: { $0.url == url }) {
                // Keep the last good catalogue visible when a refresh fails.
                sources[sourceIndex].error = sources[sourceIndex].source == nil ? error.localizedDescription : nil
                sources[sourceIndex].isLoading = false
            }
        }
    }

    private func loadStoredSources() {
        let stored = UserDefaults.standard.array(forKey: defaultsKey) as? [String] ?? []
        let flags = UserDefaults.standard.dictionary(forKey: udidFlagsKey) as? [String: Bool] ?? [:]
        let urls = stored.compactMap { URL(string: $0) }
        self.sources = urls.map { SourceItem(url: $0, isLoading: false, passUDID: flags[$0.absoluteString] ?? false) }
        for index in sources.indices {
            let url = sources[index].url
            if let data = cachedData(for: url),
               let cachedSource = try? AltStoreSourceLoader.decode(from: data, baseURL: url) {
                sources[index].source = cachedSource
            }
        }
    }

    private func persistSources() {
        UserDefaults.standard.set(sources.map { $0.url.absoluteString }, forKey: defaultsKey)
        UserDefaults.standard.set(
            Dictionary(uniqueKeysWithValues: sources.map { ($0.url.absoluteString, $0.passUDID) }),
            forKey: udidFlagsKey)
    }

    /// A source address that already carries a udid parameter or
    /// placeholder clearly expects one, so its toggle defaults on.
    static func suggestsPassUDID(_ rawValue: String) -> Bool {
        let lower = rawValue.lowercased()
        return lower.contains("udid=") || lower.contains("{udid}")
            || lower.contains("[udid]") || lower.contains("%udid%")
            || lower.contains("$udid")
    }

    private func normalizeSourceURL(from rawValue: String) -> URL? {
        var trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // Accept share text that contains a URL among other words.
        if let range = trimmed.range(of: #"https?://[^\s<>"']+"#, options: .regularExpression) {
            trimmed = String(trimmed[range]).trimmingCharacters(in: CharacterSet(charactersIn: "，。；;）)】]"))
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed)
        }
        // GitHub shorthand: owner/repo
        if trimmed.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil {
            return URL(string: "https://github.com/\(trimmed)/releases")
        }
        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }
        guard let url = AltStoreSourceLoader.flexibleURL(from: trimmed), let scheme = url.scheme, !scheme.isEmpty else {
            return nil
        }
        return AltStoreSourceLoader.canonicalGitHubURL(url) ?? url
    }

    private func importedSourcesDirectory() throws -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documents.appendingPathComponent("ImportedSources", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

private extension AltStoreSourcesViewModel {
    func cachedData(for url: URL) -> Data? {
        guard let fileURL = cacheFileURL(for: url) else { return nil }
        return try? Data(contentsOf: fileURL)
    }

    func storeCache(_ data: Data, for url: URL) {
        guard let fileURL = cacheFileURL(for: url) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func cacheFileURL(for url: URL) -> URL? {
        guard let directory = ensureCacheDirectory() else { return nil }
        return directory.appendingPathComponent(cacheFileName(for: url))
    }

    func ensureCacheDirectory() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent(cacheDirectoryName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return directory
    }

    func cacheFileName(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }

    func removeCache(for url: URL) {
        guard let fileURL = cacheFileURL(for: url) else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }
}

enum AltStoreSourceLoader {
    private typealias JSONObject = [String: Any]

    struct GitHubTarget {
        let owner: String
        let repo: String
        let tag: String?
        let latestOnly: Bool

        var apiURL: URL {
            if let tag {
                let encoded = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag
                return URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases/tags/\(encoded)")!
            }
            if latestOnly {
                return URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases/latest")!
            }
            return URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=30")!
        }

        var pageURL: URL {
            if let tag {
                return URL(string: "https://github.com/\(owner)/\(repo)/releases/tag/\(tag)")!
            }
            return URL(string: "https://github.com/\(owner)/\(repo)/releases")!
        }
    }

    static func canonicalGitHubURL(_ url: URL) -> URL? {
        githubTarget(from: url)?.pageURL
    }

    static func githubTarget(from url: URL) -> GitHubTarget? {
        let host = url.host?.lowercased() ?? ""
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if host == "api.github.com" {
            guard parts.count >= 4, parts[0] == "repos", parts[3] == "releases" else { return nil }
            if parts.count >= 6, parts[4] == "tags" {
                return GitHubTarget(owner: parts[1], repo: parts[2], tag: parts[5], latestOnly: false)
            }
            return GitHubTarget(owner: parts[1], repo: parts[2], tag: nil, latestOnly: parts.count >= 5 && parts[4] == "latest")
        }
        guard host == "github.com" || host == "www.github.com", parts.count >= 2 else { return nil }
        let owner = parts[0]
        let repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        // A raw/blob JSON link is a normal JSON source, not a Releases source.
        if parts.count >= 3, ["blob", "raw", "tree"].contains(parts[2]) {
            return nil
        }
        if parts.count >= 5, parts[2] == "releases", parts[3] == "tag" {
            return GitHubTarget(owner: owner, repo: repo, tag: parts[4], latestOnly: false)
        }
        if parts.count >= 4, parts[2] == "releases", parts[3] == "latest" {
            return GitHubTarget(owner: owner, repo: repo, tag: nil, latestOnly: true)
        }
        if parts.count == 2 || (parts.count >= 3 && parts[2] == "releases") {
            return GitHubTarget(owner: owner, repo: repo, tag: nil, latestOnly: false)
        }
        return nil
    }

    /// Device UDID manually entered on the Sources page (shared storage
    /// with the existing JIT UDID field). Never read from the device.
    static var deviceUDID: String {
        (LCUtils.appGroupUserDefault.string(forKey: "LCDeviceUDID") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Attach the user-entered UDID to a source/download URL.
    /// ESign-style sources identify paid devices via `?udid=...`
    /// (e.g. `source.json?udid=xx`); some use a placeholder instead.
    /// - Placeholder forms ({udid}, [udid], %UDID%, $UDID) are replaced.
    /// - An existing udid query item is replaced with the entered value.
    /// - Otherwise `udid=` is appended only when `appendIfMissing` is
    ///   true (source requests, and downloads on the source's own host),
    ///   so the UDID never leaks to unrelated hosts.
    /// Empty UDID returns the URL untouched.
    static func applyingDeviceUDID(to url: URL, appendIfMissing: Bool) -> URL {
        let udid = deviceUDID
        guard !udid.isEmpty else { return url }
        let encoded = udid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? udid
        var text = url.absoluteString
        var replacedPlaceholder = false
        for placeholder in ["{udid}", "{UDID}", "[udid]", "[UDID]", "%UDID%", "$UDID"] {
            if text.contains(placeholder) {
                text = text.replacingOccurrences(of: placeholder, with: encoded)
                replacedPlaceholder = true
            }
        }
        if replacedPlaceholder {
            return URL(string: text) ?? url
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        var items = components.queryItems ?? []
        if let index = items.firstIndex(where: { $0.name.lowercased() == "udid" }) {
            items[index] = URLQueryItem(name: items[index].name, value: udid)
        } else if appendIfMissing {
            items.append(URLQueryItem(name: "udid", value: udid))
        } else {
            return url
        }
        components.queryItems = items
        return components.url ?? url
    }

    /// Redeem an unlock code for a locked ESign-style source.
    /// Protocol (verified against live esign-ecosystem sources):
    /// GET <unlockURL>?udid=<UDID>&code=<code> answers
    /// {"code":1,"msg":"…成功…"} / {"code":0,"msg":"解锁码不存在"};
    /// the code binds the UDID server-side, after which re-fetching
    /// the source with ?udid= returns entries with downloadURL.
    /// The code itself is never sent with source/download requests.
    /// UDID + code only travel over HTTPS (http unlock URLs are
    /// upgraded to their https variant).
    /// Whether a JSON-provided unlockURL is a redeem endpoint rather
    /// than just a site/page link. Some sources put their homepage
    /// (bare root, no path/query) in unlockURL; sending udid+code
    /// there would be a wrong request, so those only serve as the
    /// get-code page link.
    static func isRedeemEndpoint(_ url: URL) -> Bool {
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !path.isEmpty { return true }
        let names = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.map { $0.name.lowercased() } ?? []
        return names.contains("udid") || names.contains("code")
    }

    static func redeemUnlockCode(unlockURL: URL, udid: String, code: String) async throws {
        guard isRedeemEndpoint(unlockURL) else {
            throw NSError(domain: "AltStoreSource", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "lc.sources.unlock.invalidURL".loc])
        }
        // Respect placeholder forms in the JSON-provided URL.
        var urlString = unlockURL.absoluteString
        let encodedUDID = udid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? udid
        let encodedCode = code.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? code
        for placeholder in ["{udid}", "{UDID}", "[udid]", "[UDID]", "%UDID%", "$UDID"] {
            urlString = urlString.replacingOccurrences(of: placeholder, with: encodedUDID)
        }
        for placeholder in ["{code}", "{CODE}", "[code]", "[CODE]", "%CODE%", "$CODE"] {
            urlString = urlString.replacingOccurrences(of: placeholder, with: encodedCode)
        }
        guard let resolvedURL = URL(string: urlString),
              var components = URLComponents(url: resolvedURL, resolvingAgainstBaseURL: false),
              components.host != nil else {
            throw NSError(domain: "AltStoreSource", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "lc.sources.unlock.invalidURL".loc])
        }
        components.scheme = "https"
        var items = (components.queryItems ?? []).filter {
            !["udid", "code"].contains($0.name.lowercased())
        }
        items.append(URLQueryItem(name: "udid", value: udid))
        items.append(URLQueryItem(name: "code", value: code))
        components.queryItems = items
        guard let redeemURL = components.url else {
            throw NSError(domain: "AltStoreSource", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "lc.sources.unlock.invalidURL".loc])
        }
        var request = URLRequest(url: redeemURL)
        request.setValue("LiveContainer", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: request)
        var message: String?
        var succeeded = false
        if let object = try? JSONSerialization.jsonObject(with: data),
           let dict = object as? [String: Any] {
            message = (dict["msg"] as? String) ?? (dict["message"] as? String)
            if let codeValue = dict["code"] as? NSNumber {
                succeeded = codeValue.intValue == 1
            } else if let codeValue = dict["code"] as? String {
                succeeded = codeValue == "1" || codeValue.lowercased() == "true"
            }
            if !succeeded, let message, message.contains("成功") {
                succeeded = true
            }
        }
        guard succeeded else {
            throw NSError(domain: "AltStoreSource", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: message ?? "lc.sources.unlock.failed".loc])
        }
    }

    static func load(from url: URL, passUDID: Bool = false) async throws -> (AltStoreSource, Data) {
        if url.isFileURL {
            let data = try Data(contentsOf: url)
            return (try decode(from: data, baseURL: url), data)
        }
        let isGitHub = githubTarget(from: url) != nil
        let requestURL = isGitHub ? (githubTarget(from: url)?.apiURL ?? url)
            : (passUDID ? applyingDeviceUDID(to: url, appendIfMissing: true) : url)
        var request = URLRequest(url: requestURL)
        request.setValue("LiveContainer", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if requestURL.host == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            if httpResponse.statusCode == 403 || httpResponse.statusCode == 429 {
                throw NSError(domain: "AltStoreSource", code: httpResponse.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "请求过于频繁或被源站限制（HTTP \(httpResponse.statusCode)），稍后再刷新"])
            }
            throw NSError(domain: "AltStoreSource", code: httpResponse.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode)"])
        }
        return (try decode(from: data, baseURL: url), data)
    }

    static func decode(from data: Data, baseURL: URL) throws -> AltStoreSource {
        let object = try parseJSON(from: data)
        if let target = githubTarget(from: baseURL) {
            return try decodeGitHub(object, target: target)
        }
        return try decodeGeneric(object, baseURL: baseURL)
    }

    /// Tolerant JSON parsing for real-world sources. Some ESign-style
    /// endpoints return a BOM, wrap JSON in HTML/JSONP, embed raw
    /// newlines inside strings, or leave trailing commas — all of which
    /// make strict JSONSerialization reject the whole source.
    static func parseJSON(from data: Data) throws -> Any {
        if let object = try? JSONSerialization.jsonObject(with: data) {
            return object
        }
        guard var text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1) else {
            throw NSError(domain: "AltStoreSource", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "无法解析这个软件源：返回内容不是有效的 JSON"])
        }
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        // Extract the JSON payload from HTML / JSONP wrappers.
        if let start = text.firstIndex(where: { $0 == "{" || $0 == "[" }) {
            let closing: Character = text[start] == "{" ? "}" : "]"
            if let end = text.lastIndex(of: closing), end > start {
                text = String(text[start...end])
            } else {
                text = String(text[start...])
            }
        }
        if let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
            return object
        }
        let repaired = repairJSON(text)
        do {
            return try JSONSerialization.jsonObject(with: Data(repaired.utf8))
        } catch {
            throw NSError(domain: "AltStoreSource", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "无法解析这个软件源：返回内容不是有效的 JSON"])
        }
    }

    /// Escape raw control characters inside string literals and drop
    /// trailing commas before `]` / `}`.
    private static func repairJSON(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var inString = false
        var escaped = false
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            if inString {
                if escaped {
                    result.append(character)
                    escaped = false
                } else if character == "\\" {
                    result.append(character)
                    escaped = true
                } else if character == "\"" {
                    result.append(character)
                    inString = false
                } else if character == "\n" {
                    result += "\\n"
                } else if character == "\r" {
                    result += "\\r"
                } else if character == "\t" {
                    result += "\\t"
                } else if let scalar = character.unicodeScalars.first,
                          character.unicodeScalars.count == 1, scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.append(character)
                }
            } else if character == "\"" {
                result.append(character)
                inString = true
            } else if character == "," {
                // Skip a trailing comma directly before ] or }.
                var next = index + 1
                while next < characters.count, characters[next].isWhitespace {
                    next += 1
                }
                if next < characters.count, characters[next] == "]" || characters[next] == "}" {
                    continue
                }
                result.append(character)
            } else {
                result.append(character)
            }
        }
        return result
    }

    /// URL parsing that percent-encodes characters URL(string:) rejects,
    /// e.g. unencoded Chinese file names in download/icon links
    /// (`.../全能签.ipa`). Existing `%XX` escapes are left untouched.
    static func flexibleURL(from string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil,
           trimmed.unicodeScalars.allSatisfy({ $0.isASCII }) {
            return url
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%")
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return URL(string: trimmed)
        }
        return URL(string: encoded)
    }

    // MARK: - Generic / AltStore / ESign JSON

    private static func decodeGeneric(_ object: Any, baseURL: URL) throws -> AltStoreSource {
        var root: JSONObject = [:]
        var rawApps: [JSONObject] = []
        if let array = object as? [Any] {
            rawApps = array.compactMap { $0 as? JSONObject }
        } else if let dict = object as? JSONObject {
            root = dict
            for key in ["apps", "data", "list", "results", "items"] {
                if let array = dict[key] as? [Any] {
                    rawApps = array.compactMap { $0 as? JSONObject }
                    break
                }
            }
            // Some sources nest the catalogue one level deeper,
            // e.g. { "data": { "apps": [...] } }.
            if rawApps.isEmpty {
                for key in ["data", "result", "source"] {
                    guard let nested = dict[key] as? JSONObject else { continue }
                    for nestedKey in ["apps", "list", "items"] {
                        if let array = nested[nestedKey] as? [Any] {
                            rawApps = array.compactMap { $0 as? JSONObject }
                            break
                        }
                    }
                    if !rawApps.isEmpty { break }
                }
            }
            // A single-app JSON object.
            if rawApps.isEmpty, string(in: dict, keys: ["downloadURL", "downloadUrl", "ipaUrl"]) != nil {
                rawApps = [dict]
            }
        }
        guard !rawApps.isEmpty else {
            throw NSError(domain: "AltStoreSource", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "无法解析这个软件源"])
        }

        let fallbackTint = string(in: root, keys: ["tintColor", "color"])
        // ESign-style sources put the unlock/purchase page at the top level.
        let sourceUnlockURL = url(string(in: root, keys: ["unlockURL", "unlockUrl"]), baseURL: baseURL)
        let sourcePayURL = url(string(in: root, keys: ["payURL", "payUrl"]), baseURL: baseURL)
        var orderedKeys: [String] = []
        var grouped: [String: AltStoreSourceApp] = [:]
        for rawApp in rawApps {
            guard let app = buildApp(rawApp, baseURL: baseURL, fallbackTint: fallbackTint, unlockURL: sourceUnlockURL) else { continue }
            // ESign-style sources repeat one app per version. Merge those rows;
            // variants with different names stay separate.
            let key = app.bundleIdentifier.lowercased() + "|" + normalizedAppName(app.name)
            if let existing = grouped[key] {
                grouped[key] = merge(existing, app)
            } else {
                grouped[key] = app
                orderedKeys.append(key)
            }
        }
        let apps = orderedKeys.compactMap { grouped[$0] }
        guard !apps.isEmpty else {
            throw NSError(domain: "AltStoreSource", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "无法解析这个软件源"])
        }

        let name = string(in: root, keys: ["name", "title", "sourceName"])
            ?? baseURL.host
            ?? (baseURL.isFileURL ? baseURL.deletingPathExtension().lastPathComponent : "软件源")
        return AltStoreSource(
            name: name,
            identifier: string(in: root, keys: ["identifier", "id", "sourceIdentifier"]),
            subtitle: string(in: root, keys: ["subtitle"]),
            description: string(in: root, keys: ["description", "message", "localizedDescription"]),
            iconURL: url(string(in: root, keys: ["iconURL", "sourceicon", "sourceIcon", "icon", "iconUrl"]), baseURL: baseURL),
            headerURL: url(string(in: root, keys: ["headerURL", "headerUrl"]), baseURL: baseURL),
            tintColor: color(from: fallbackTint),
            website: url(string(in: root, keys: ["website", "homepage", "pageURL", "webSite"]), baseURL: baseURL),
            unlockURL: sourceUnlockURL,
            payURL: sourcePayURL,
            apps: apps
        )
    }

    private static func buildApp(_ raw: JSONObject, baseURL: URL, fallbackTint: String?, unlockURL: URL?) -> AltStoreSourceApp? {
        guard let name = string(in: raw, keys: ["name", "title", "appName", "app_name"]) else { return nil }
        let bundleIdentifier = string(in: raw, keys: ["bundleIdentifier", "bundleId", "bundleID", "bundle_id", "packageName"])
            ?? "unknown.\(slug(name))"
        var versions: [AltStoreSourceAppVersion] = []
        if let nested = raw["versions"] as? [Any] {
            versions = nested.compactMap { ($0 as? JSONObject).flatMap { buildVersion($0, baseURL: baseURL, fallback: raw, unlockURL: unlockURL) } }
        }
        if versions.isEmpty, let flat = buildVersion(raw, baseURL: baseURL, fallback: raw, unlockURL: unlockURL) {
            versions = [flat]
        }
        guard !versions.isEmpty else { return nil }
        versions = sortedVersions(versions)
        return AltStoreSourceApp(
            name: name,
            bundleIdentifier: bundleIdentifier,
            developerName: string(in: raw, keys: ["developerName", "developer", "author"]),
            subtitle: string(in: raw, keys: ["subtitle", "category"]),
            description: string(in: raw, keys: ["localizedDescription", "description", "versionDescription"]),
            iconURL: url(string(in: raw, keys: ["iconURL", "iconUrl", "icon_url", "icon", "logo"]), baseURL: baseURL),
            tintColor: color(from: string(in: raw, keys: ["tintColor", "color"]) ?? fallbackTint),
            screenshots: screenshotURLs(raw, baseURL: baseURL),
            versions: versions,
            latestVersion: versions.first,
            isBeta: bool(in: raw, keys: ["beta", "isBeta", "prerelease"]) ?? false
        )
    }

    private static func buildVersion(_ raw: JSONObject, baseURL: URL, fallback: JSONObject, unlockURL: URL?) -> AltStoreSourceAppVersion? {
        let lockFlag = (bool(in: raw, keys: ["lock", "locked", "isLocked"]) ?? false)
            || (bool(in: fallback, keys: ["lock", "locked", "isLocked"]) ?? false)
        let downloadString = string(in: raw, keys: ["downloadURL", "downloadUrl", "download_url", "ipaUrl", "ipaURL", "ipa_url", "fileURL", "fileUrl", "url"])
        let parsedDownloadURL = downloadString.flatMap { url($0, baseURL: baseURL) }
        // ESign-style `lock: "1"` only means the entry is gated in the
        // signing-tool ecosystem. When the source has already authorized
        // this device (e.g. the request carried a paid UDID) it returns a
        // real downloadURL alongside lock:"1" — that entry is installable
        // and must not be blocked. Only an entry with no usable download
        // link is truly locked; keep it visible (pointing at the source's
        // unlock/purchase page) so the user sees why it cannot install.
        // Button/intercept rule, solely by downloadURL presence:
        // has a download link -> 安装; none -> 解锁. The ESign `lock`
        // flag is not a basis for either (authorized sources return
        // lock:"1" together with a real downloadURL).
        let downloadURL: URL
        let hasDownloadURL = parsedDownloadURL != nil
        let isLocked = !hasDownloadURL
        if let parsedDownloadURL {
            downloadURL = parsedDownloadURL
        } else if lockFlag
                    || string(in: raw, keys: ["iconURL", "iconUrl", "icon_url", "icon", "logo"]) != nil
                    || string(in: raw, keys: ["versionDescription", "localizedDescription", "description"]) != nil {
            // Locked/info entry without a download link (e.g. 联系客服
            // carrying authorization status in its description): keep
            // it visible with an unlock button. Only entries with
            // neither link, lock, icon nor description are dropped.
            downloadURL = unlockURL ?? baseURL
        } else {
            return nil
        }
        let version = string(in: raw, keys: ["version", "versionName", "tag", "tagName"]) ?? "未知版本"
        var sha = string(in: raw, keys: ["sha256", "sha-256", "hash"])
        if let shaValue = sha, shaValue.lowercased().hasPrefix("sha256:") {
            sha = String(shaValue.dropFirst("sha256:".count))
        }
        return AltStoreSourceAppVersion(
            version: version,
            buildVersion: string(in: raw, keys: ["buildVersion", "buildNumber", "build"]),
            releaseDate: parseDate(string(in: raw, keys: ["date", "versionDate", "releaseDate", "publishedAt", "updatedAt"])),
            localizedDescription: string(in: raw, keys: ["localizedDescription", "versionDescription", "description", "changelog", "releaseNotes"])
                ?? string(in: fallback, keys: ["versionDescription"]),
            downloadURL: downloadURL,
            size: int64(in: raw, keys: ["size", "fileSize", "ipaSize"]),
            minimumOSVersion: string(in: raw, keys: ["minimumOSVersion", "minOSVersion", "minimumVersion"]),
            sha256: sha,
            isLocked: isLocked,
            hasDownloadURL: hasDownloadURL,
            isLanZouCloud: (bool(in: raw, keys: ["isLanZouCloud", "lanzou", "isLanzou"]) ?? false)
                || (bool(in: fallback, keys: ["isLanZouCloud", "lanzou", "isLanzou"]) ?? false),
            isPrerelease: bool(in: raw, keys: ["prerelease", "beta", "isBeta"]) ?? false
        )
    }


    private static func merge(_ first: AltStoreSourceApp, _ second: AltStoreSourceApp) -> AltStoreSourceApp {
        var seen = Set<String>()
        var versions: [AltStoreSourceAppVersion] = []
        for version in first.versions + second.versions {
            let key = version.version + "|" + version.downloadURL.absoluteString
            if seen.insert(key).inserted {
                versions.append(version)
            }
        }
        versions = sortedVersions(versions)
        let newest = versions.first
        let newestApp = newest?.downloadURL == second.latestVersion?.downloadURL ? second : first
        return AltStoreSourceApp(
            name: first.name,
            bundleIdentifier: first.bundleIdentifier,
            developerName: newestApp.developerName ?? first.developerName,
            subtitle: newestApp.subtitle ?? first.subtitle,
            description: newestApp.description ?? first.description,
            iconURL: newestApp.iconURL ?? first.iconURL,
            tintColor: newestApp.tintColor ?? first.tintColor,
            screenshots: newestApp.screenshots.isEmpty ? first.screenshots : newestApp.screenshots,
            versions: versions,
            latestVersion: newest,
            isBeta: first.isBeta || second.isBeta
        )
    }

    // MARK: - GitHub Releases

    private static func decodeGitHub(_ object: Any, target: GitHubTarget) throws -> AltStoreSource {
        var releases: [JSONObject] = []
        if let array = object as? [Any] {
            releases = array.compactMap { $0 as? JSONObject }
        } else if let dict = object as? JSONObject {
            if dict["assets"] != nil {
                releases = [dict]
            } else if let message = string(in: dict, keys: ["message"]) {
                throw NSError(domain: "AltStoreSource", code: 0, userInfo: [NSLocalizedDescriptionKey: message])
            }
        }

        var orderedKeys: [String] = []
        var grouped: [String: AltStoreSourceApp] = [:]
        let iconURL = URL(string: "https://github.com/\(target.owner).png?size=128")
        for release in releases {
            if bool(in: release, keys: ["draft"]) == true { continue }
            let tag = string(in: release, keys: ["tag_name", "tagName", "name"]) ?? ""
            let version = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
            let date = parseDate(string(in: release, keys: ["published_at", "created_at"]))
            let notes = string(in: release, keys: ["body"])
            let prerelease = bool(in: release, keys: ["prerelease"]) ?? false
            let assets = (release["assets"] as? [Any] ?? []).compactMap { $0 as? JSONObject }
            for asset in assets {
                guard let assetName = string(in: asset, keys: ["name"]),
                      assetName.lowercased().hasSuffix(".ipa"),
                      let downloadString = string(in: asset, keys: ["browser_download_url", "downloadURL"]),
                      let downloadURL = URL(string: downloadString) else {
                    continue
                }
                let shape = assetShape(assetName)
                let appName = displayName(assetName: assetName, repo: target.repo, assetCount: assets.filter {
                    (string(in: $0, keys: ["name"]) ?? "").lowercased().hasSuffix(".ipa")
                }.count)
                var sha = string(in: asset, keys: ["digest", "sha256"])
                if let shaValue = sha, shaValue.lowercased().hasPrefix("sha256:") {
                    sha = String(shaValue.dropFirst("sha256:".count))
                }
                let versionEntry = AltStoreSourceAppVersion(
                    version: version.isEmpty ? "未知版本" : version,
                    buildVersion: nil,
                    releaseDate: date,
                    localizedDescription: notes,
                    downloadURL: downloadURL,
                    size: int64(in: asset, keys: ["size"]),
                    minimumOSVersion: nil,
                    sha256: sha,
                    isLocked: false,
                    hasDownloadURL: true,
                    isLanZouCloud: false,
                    isPrerelease: prerelease
                )
                let app = AltStoreSourceApp(
                    name: appName,
                    bundleIdentifier: "github.\(slug(target.owner)).\(slug(target.repo)).\(slug(shape))",
                    developerName: target.owner,
                    subtitle: "\(target.owner)/\(target.repo)",
                    description: notes,
                    iconURL: iconURL,
                    tintColor: nil,
                    screenshots: [],
                    versions: [versionEntry],
                    latestVersion: versionEntry,
                    isBeta: prerelease
                )
                let key = shape.lowercased()
                if let existing = grouped[key] {
                    grouped[key] = merge(existing, app)
                } else {
                    grouped[key] = app
                    orderedKeys.append(key)
                }
            }
        }

        let apps = orderedKeys.compactMap { grouped[$0] }
        guard !apps.isEmpty else {
            throw NSError(domain: "AltStoreSource", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "这个 GitHub 仓库的 Release 里没有找到 IPA 文件"])
        }
        return AltStoreSource(
            name: "\(target.owner)/\(target.repo)",
            identifier: "github.\(target.owner).\(target.repo)",
            subtitle: "GitHub Releases",
            description: nil,
            iconURL: iconURL,
            headerURL: nil,
            tintColor: nil,
            website: target.pageURL,
            unlockURL: nil,
            payURL: nil,
            apps: apps
        )
    }

    private static func assetShape(_ assetName: String) -> String {
        var name = (assetName as NSString).deletingPathExtension
        // Remove version-like number runs so the same asset across releases groups together.
        name = name.replacingOccurrences(of: #"[0-9]+(?:[._-][0-9]+)*"#, with: "#", options: .regularExpression)
        name = name.replacingOccurrences(of: #"[-_ .]+"#, with: "-", options: .regularExpression)
        return name.trimmingCharacters(in: CharacterSet(charactersIn: "-#"))
    }

    private static func displayName(assetName: String, repo: String, assetCount: Int) -> String {
        if assetCount <= 1 { return repo }
        var name = (assetName as NSString).deletingPathExtension
        name = name.replacingOccurrences(of: #"[-_]?v?[0-9]+(?:\.[0-9]+){1,3}.*$"#, with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: #"[-_]+$"#, with: "", options: .regularExpression)
        return name.isEmpty ? repo : name
    }

    // MARK: - Flexible field helpers

    private static func string(in dict: JSONObject, keys: [String]) -> String? {
        for key in keys {
            guard let value = dict[key] else { continue }
            if let string = value as? String {
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            } else if let number = value as? NSNumber {
                return number.stringValue
            }
        }
        return nil
    }

    private static func int64(in dict: JSONObject, keys: [String]) -> Int64? {
        for key in keys {
            guard let value = dict[key] else { continue }
            if let number = value as? NSNumber { return Int64(number.doubleValue.rounded()) }
            if let string = value as? String, let parsed = parseByteCount(string) {
                return parsed
            }
        }
        return nil
    }

    /// Sizes in ESign-style sources are often float strings such as
    /// "9384755.2" (and occasionally carry a unit). Parse as Double so
    /// the fractional part is not concatenated into a 10x value.
    private static func parseByteCount(_ string: String) -> Int64? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: "")
        guard !trimmed.isEmpty else { return nil }
        let lowercased = trimmed.lowercased()
        var multiplier = 1.0
        for (unit, factor) in [("gb", 1_000_000_000.0), ("mb", 1_000_000.0), ("kb", 1_000.0),
                               ("gib", 1_073_741_824.0), ("mib", 1_048_576.0), ("kib", 1_024.0)] {
            if lowercased.hasSuffix(unit) {
                multiplier = factor
                break
            }
        }
        let numericPrefix = trimmed.prefix { $0.isNumber || $0 == "." }
        guard let value = Double(numericPrefix), value > 0 else { return nil }
        return Int64((value * multiplier).rounded())
    }

    private static func bool(in dict: JSONObject, keys: [String]) -> Bool? {
        for key in keys {
            guard let value = dict[key] else { continue }
            if let bool = value as? Bool { return bool }
            if let number = value as? NSNumber { return number.boolValue }
            if let string = value as? String {
                switch string.trimmingCharacters(in: .whitespaces).lowercased() {
                case "1", "true", "yes": return true
                case "0", "false", "no", "": return false
                default: continue
                }
            }
        }
        return nil
    }

    private static func screenshotURLs(_ raw: JSONObject, baseURL: URL) -> [URL] {
        for key in ["screenshotURLs", "screenshots", "screenshotUrls", "screenshotURL"] {
            if let single = raw[key] as? String, let singleURL = url(single, baseURL: baseURL) {
                return [singleURL]
            }
            guard let array = raw[key] as? [Any] else { continue }
            let urls = array.compactMap { item -> URL? in
                if let string = item as? String {
                    return url(string, baseURL: baseURL)
                }
                if let dict = item as? JSONObject {
                    return url(string(in: dict, keys: ["url", "imageURL", "imageUrl"]), baseURL: baseURL)
                }
                return nil
            }
            if !urls.isEmpty { return urls }
        }
        return []
    }

    private static func sortedVersions(_ versions: [AltStoreSourceAppVersion]) -> [AltStoreSourceAppVersion] {
        versions.sorted { lhs, rhs in
            if let leftDate = lhs.releaseDate, let rightDate = rhs.releaseDate, leftDate != rightDate {
                return leftDate > rightDate
            }
            let comparison = compareVersions(lhs.version, rhs.version)
            if comparison != .orderedSame {
                return comparison == .orderedDescending
            }
            return (lhs.buildVersion ?? "") > (rhs.buildVersion ?? "")
        }
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let leftParts = lhs.split(whereSeparator: { !$0.isNumber }).map { Int($0) ?? 0 }
        let rightParts = rhs.split(whereSeparator: { !$0.isNumber }).map { Int($0) ?? 0 }
        for index in 0..<max(leftParts.count, rightParts.count) {
            let left = index < leftParts.count ? leftParts[index] : 0
            let right = index < rightParts.count ? rightParts[index] : 0
            if left != right {
                return left > right ? .orderedDescending : .orderedAscending
            }
        }
        return lhs.compare(rhs)
    }

    private static func normalizedAppName(_ name: String) -> String {
        name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func slug(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let mapped = value.lowercased().unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(mapped).replacingOccurrences(of: #"-+"#, with: "-", options: .regularExpression)
        return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private static func parseDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: value) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) { return date }
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd", "yyyy/MM/dd HH:mm:ss", "yyyy/MM/dd"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    private static func url(_ string: String?, baseURL: URL) -> URL? {
        guard let string, !string.isEmpty else { return nil }
        if let absoluteURL = flexibleURL(from: string), absoluteURL.scheme != nil {
            return absoluteURL
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%")
        let encoded = string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
        return URL(string: encoded, relativeTo: baseURL)?.absoluteURL
    }

    private static func color(from hex: String?) -> Color? {
        guard let hex else { return nil }
        return Color(hexString: hex)
    }
}

private extension Color {
    init?(hexString: String) {
        var cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.replacingOccurrences(of: "#", with: "")
        if cleaned.count == 3 {
            var expanded = ""
            for character in cleaned {
                expanded.append(character)
                expanded.append(character)
            }
            cleaned = expanded
        }
        if cleaned.count == 6 {
            cleaned.append("FF")
        }
        guard cleaned.count == 8, let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        let red = Double((value & 0xFF00_0000) >> 24) / 255.0
        let green = Double((value & 0x00FF_0000) >> 16) / 255.0
        let blue = Double((value & 0x0000_FF00) >> 8) / 255.0
        let alpha = Double(value & 0x0000_00FF) / 255.0
        self = Color(red: red, green: green, blue: blue, opacity: alpha)
    }
}

struct LCSourcesView: View {
    @StateObject private var viewModel = AltStoreSourcesViewModel()
    @State private var errorMessage: String?
    @State private var sourcePendingRemoval: AltStoreSourcesViewModel.SourceItem?
    @ObservedObject public var searchContext: SearchContext = SearchContext()
    @State private var expandedSources: Set<URL> = []
    @State private var isManagingSources = false
    @State private var unlockContext: UnlockContext?
    
    @EnvironmentObject private var sharedModel : SharedModel
    
    @State private var isViewAppeared = false
    
    var body: some View {
        NavigationView {
            Group {
                if viewModel.sources.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "link.badge.plus")
                            .font(.system(size: 48))
                            .foregroundColor(.secondary)
                        Text("还没有软件源，点右上角 + 添加")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 16) {
                            ForEach(viewModel.sources, id: \.id) { item in
                                let apps = filteredApps(for: item)
                                AltStoreSourceSectionView(
                                    item: item,
                                    filteredApps: apps,
                                    isFiltering: isFiltering,
                                    isExpanded: expandedSources.contains(item.id),
                                    installedVersions: installedVersions,
                                    onRefresh: { Task { await viewModel.refreshSource(item) } },
                                    onInstall: { app, version in install(app: app, version: version, item: item) },
                                    onRemove: { sourcePendingRemoval = item },
                                    toggleExpanded: { toggleExpansion(for: item.id) }
                                )
                                .padding(.horizontal)
                                .animation(.easeInOut, value: apps.count)
                            }
                            
                            if totalFilteredAppCount == 0 {
                                VStack(spacing: 8) {
                                    Text("没有找到 App")
                                        .foregroundStyle(.gray)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 160, alignment: .center)
                                .padding(.horizontal)
                            }
                        }
                        .padding(.vertical)
                    }
                }
            }
            .navigationTitle("软件源")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if viewModel.isRefreshingAll {
                        ProgressView()
                    } else {
                        Button("刷新全部", systemImage: "arrow.clockwise") {
                            Task { await viewModel.refreshAllSources() }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("添加软件源", systemImage: "plus") {
                        isManagingSources = true
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .alert("lc.common.error".loc, isPresented: Binding<Bool>(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } })
        ) {
            Button("lc.common.ok".loc, role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("删除软件源？", isPresented: Binding(
            get: { sourcePendingRemoval != nil },
            set: { if !$0 { sourcePendingRemoval = nil } })
        ) {
            Button("lc.common.remove".loc, role: .destructive) {
                if let sourcePendingRemoval {
                    viewModel.removeSource(sourcePendingRemoval)
                }
                sourcePendingRemoval = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                sourcePendingRemoval = nil
            }
        } message: {
            if let name = sourcePendingRemoval?.displayName {
                Text("确定要删除「\(name)」吗？")
            } else {
                Text("确定要删除这个软件源吗？")
            }
        }
        .sheet(isPresented: $isManagingSources) {
            if #available(iOS 16.0, *) {
                ManageSourcesSheet(
                    viewModel: viewModel,
                    isPresented: $isManagingSources,
                    onAdd: { rawValue, passUDID in
                        await handleAddSource(rawValue, passUDID: passUDID)
                    }
                )
                .presentationDetents([.large])
            } else {
                ManageSourcesSheet(
                    viewModel: viewModel,
                    isPresented: $isManagingSources,
                    onAdd: { rawValue, passUDID in
                        await handleAddSource(rawValue, passUDID: passUDID)
                    }
                )
            }
        }
        .sheet(item: $unlockContext) { context in
            UnlockSourceSheet(
                item: context.item,
                app: context.app,
                savedCode: viewModel.unlockCode(for: context.item),
                onRedeemed: { code in
                    viewModel.setUnlockCode(code, for: context.item)
                    // Redeeming binds the UDID server-side; from now on
                    // this source must be fetched with ?udid= to see
                    // the unlocked entries.
                    viewModel.setPassUDID(true, for: context.item)
                },
                onClearCode: { viewModel.setUnlockCode("", for: context.item) }
            )
        }
        .searchable(text: $searchContext.query, placement: .navigationBarDrawer(displayMode: .always))

        .onAppear {
            if sharedModel.selectedTab == .sources {
                viewModel.loadSourcesIfNeeded()
            }
            expandedSources = []
            if !isViewAppeared {
                guard sharedModel.selectedTab == .sources, let link = sharedModel.deepLink else { return }
                sharedModel.deepLink = nil
                handleURL(url: link)
                isViewAppeared = true
            }
        }
        .onChange(of: sharedModel.selectedTab) { tab in
            if tab == .sources {
                viewModel.loadSourcesIfNeeded()
            }
        }
        .onChange(of: viewModel.sources) { newSources in
            let newSet = Set(newSources.map { $0.id })
            expandedSources = expandedSources.intersection(newSet)
        }
        .onChange(of: sharedModel.deepLink) { link in
            guard sharedModel.selectedTab == .sources, let link else { return }
            sharedModel.deepLink = nil
            handleURL(url: link)
        }
    }
    
    private var installedVersions: [String: String] {
        var result: [String: String] = [:]
        for app in sharedModel.apps + sharedModel.hiddenApps {
            result[app.bundleIdentifier.lowercased()] = app.version
        }
        return result
    }

    private var isFiltering: Bool {
        !searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    
    private var totalFilteredAppCount: Int {
        viewModel.sources.reduce(0) { partialResult, item in
            partialResult + filteredApps(for: item).count
        }
    }
    
    private func filteredApps(for item: AltStoreSourcesViewModel.SourceItem) -> [AltStoreSourceApp] {
        guard let source = item.source else { return [] }
        let query = searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return source.apps
        }
        return source.apps.filter { app in
            let lower = query.lowercased()
            if app.name.lowercased().contains(lower) {
                return true
            }
            if app.bundleIdentifier.lowercased().contains(lower) {
                return true
            }
            if let developer = app.developerName?.lowercased(), developer.contains(lower) {
                return true
            }
            if let subtitle = app.subtitle?.lowercased(), subtitle.contains(lower) {
                return true
            }
            return false
        }
    }
    
    @MainActor
    private func handleAddSource(_ rawValue: String, passUDID: Bool = false) async -> Bool {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let error = await viewModel.addSource(from: trimmed, passUDID: passUDID)
        if let error {
            errorMessage = error
            return false
        }
        return true
    }
    
    @MainActor
    private func install(app: AltStoreSourceApp, version: AltStoreSourceAppVersion?, item: AltStoreSourcesViewModel.SourceItem) {
        guard let version = version ?? app.latestVersion else {
            errorMessage = "这个版本没有下载地址"
            return
        }
        if !version.hasDownloadURL {
            unlockContext = UnlockContext(item: item, app: app)
            return
        }
        guard version.isDirectlyInstallable else {
            switch version.nonInstallableReason {
            case "非直链条目":
                errorMessage = "这个条目不是 IPA 直链（\(version.downloadURL.scheme ?? "未知")://…），是源里的网页/书签类条目，无法直接安装"
            case "非 IPA 文件":
                errorMessage = "这个条目下载的是 .\(version.downloadURL.pathExtension) 文件，不是 IPA，无法直接安装"
            default:
                errorMessage = "这个版本是网盘/蓝奏云链接，无法直接安装，请换一个直链版本"
            }
            return
        }
        let downloadURL = item.passUDID
            ? AltStoreSourceLoader.applyingDeviceUDID(to: version.downloadURL, appendIfMissing: true)
            : version.downloadURL
        withAnimation {
            DataManager.shared.model.selectedTab = .apps
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NotificationCenter.default.post(name: NSNotification.InstallAppNotification, object: ["url": downloadURL])
        }


    }
    
    private func toggleExpansion(for id: URL) {
        withAnimation(.easeInOut) {
            if expandedSources.contains(id) {
                expandedSources.remove(id)
            } else {
                expandedSources.insert(id)
            }
        }
    }
    
    func handleURL(url : URL) {
        if url.host == "source" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var sourceUrl : String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "url", let installUrl1 = queryItem.value {
                        sourceUrl = installUrl1
                    }
                }
                if let sourceUrl {
                    DataManager.shared.model.selectedTab = .sources
                    Task { await handleAddSource(sourceUrl, passUDID: AltStoreSourcesViewModel.suggestsPassUDID(sourceUrl)) }
                }
            }
        }
    }
}

private struct ManageSourcesSheet: View {
    @ObservedObject var viewModel: AltStoreSourcesViewModel
    @Binding var isPresented: Bool
    let onAdd: (String, Bool) async -> Bool
    
    @State private var manualSourceValue = ""
    @State private var passUDID = false
    @State private var passUDIDTouched = false
    @State private var isAddingManual = false
    @State private var isImportingJSON = false
    @State private var importError: String?
    @State private var sourcePendingRemoval: AltStoreSourcesViewModel.SourceItem?
    @FocusState private var isManualFieldFocused: Bool
    @AppStorage("LCDeviceUDID", store: LCUtils.appGroupUserDefault) private var deviceUDID: String = ""
    @State private var initialUDID: String?
    
    var body: some View {
        NavigationView {
            List {
                Section {
                    HStack {
                        Text("lc.sources.deviceUDID".loc)
                        Spacer()
                        TextField("UDID", text: $deviceUDID)
                            .multilineTextAlignment(.trailing)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        if !deviceUDID.isEmpty {
                            Button {
                                deviceUDID = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("lc.sources.clearUDID".loc)
                        }
                    }
                }
                
                Section {
                    if viewModel.sources.isEmpty {
                        Text("还没有软件源，点右上角 + 添加")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.sources, id: \.id) { item in
                            HStack(alignment: .top, spacing: 12) {
                                SourceIconView(url: resolvedIconURL(for: item))
                                    .frame(width: 36, height: 36)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.displayName)
                                        .bold()
                                    Text(item.url.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                    Toggle("lc.sources.passUDID".loc, isOn: Binding(
                                        get: { item.passUDID },
                                        set: { viewModel.setPassUDID($0, for: item) }
                                    ))
                                    .font(.subheadline)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    sourcePendingRemoval = item
                                } label: {
                                    Label("删除软件源", systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    Text("当前软件源")
                }
                
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("https://example.com/source.json", text: $manualSourceValue)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .focused($isManualFieldFocused)
                            .onChange(of: manualSourceValue) { newValue in
                                if !passUDIDTouched {
                                    passUDID = AltStoreSourcesViewModel.suggestsPassUDID(newValue)
                                }
                            }
                        
                        Toggle("lc.sources.passUDID".loc, isOn: Binding(
                            get: { passUDID },
                            set: { passUDID = $0; passUDIDTouched = true }
                        ))
                        
                        Button {
                            attemptManualAdd()
                        } label: {
                            if isAddingManual {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text("添加软件源")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(manualSourceValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingManual)

                        HStack(spacing: 12) {
                            Button {
                                if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                                    manualSourceValue = pasted
                                    attemptManualAdd()
                                }
                            } label: {
                                Label("从剪贴板添加", systemImage: "doc.on.clipboard")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isAddingManual)

                            Button {
                                isImportingJSON = true
                            } label: {
                                Label("导入 JSON 文件", systemImage: "doc.badge.plus")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isAddingManual)
                        }

                        Text("支持 AltStore、轻松签、全能签软件源地址，GitHub 仓库或 Releases 页面链接，以及粘贴/导入的 JSON。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("手动添加")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("添加软件源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) {
                        isPresented = false
                    }
                }
            }
        }
        .confirmationDialog(
            "删除软件源？",
            isPresented: Binding<Bool>(
                get: { sourcePendingRemoval != nil },
                set: { if !$0 { sourcePendingRemoval = nil } }
            ),
            presenting: sourcePendingRemoval
        ) { item in
            Button("lc.common.remove".loc, role: .destructive) {
                viewModel.removeSource(item)
                sourcePendingRemoval = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                sourcePendingRemoval = nil
            }
        } message: { item in
            Text("确定要删除「\(item.displayName)」吗？")
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            if initialUDID == nil { initialUDID = deviceUDID }
        }
        .onDisappear {
            let trimmed = deviceUDID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != deviceUDID { deviceUDID = trimmed }
            if let initialUDID, initialUDID != trimmed {
                Task { await viewModel.refreshAllSources() }
            }
        }
        .fileImporter(isPresented: $isImportingJSON,
                      allowedContentTypes: [.json, .plainText, .data],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    isAddingManual = true
                    Task {
                        let error = await viewModel.addImportedSource(
                            data: data,
                            suggestedName: url.deletingPathExtension().lastPathComponent,
                            passUDID: passUDID
                        )
                        isAddingManual = false
                        if let error {
                            importError = error
                        } else {
                            isPresented = false
                        }
                    }
                } catch {
                    importError = error.localizedDescription
                }
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        .alert("lc.common.error".loc, isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("lc.common.ok".loc, role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
    }

    private func resolvedIconURL(for item: AltStoreSourcesViewModel.SourceItem) -> URL? {
        if let icon = item.primaryIconURL {
            return icon
        }
        if let existing = viewModel.sources.first(where: { $0.url == item.url }) {
            if let icon = existing.primaryIconURL {
                return icon
            }
        }
        return nil
    }
    
    private func attemptManualAdd() {
        let trimmed = manualSourceValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAddingManual else { return }
        isAddingManual = true
        Task {
            let success = await onAdd(trimmed, passUDID)
            if success {
                manualSourceValue = ""
                passUDID = false
                passUDIDTouched = false
                isManualFieldFocused = false
            }
            isAddingManual = false
        }
    }
}

private struct AltStoreSourceSectionView: View {
    let item: AltStoreSourcesViewModel.SourceItem
    let filteredApps: [AltStoreSourceApp]
    let isFiltering: Bool
    let isExpanded: Bool
    let installedVersions: [String: String]
    let onRefresh: () -> Void
    let onInstall: (AltStoreSourceApp, AltStoreSourceAppVersion?) -> Void
    let onRemove: () -> Void
    let toggleExpanded: () -> Void
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Button(action: toggleExpanded) {
                    HStack(spacing: 10) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .foregroundStyle(.secondary)
                        SourceIconView(url: item.primaryIconURL)
                            .frame(width: 36, height: 36)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        Text(item.source?.name ?? item.displayName)
                            .font(.system(.title2).bold())
                    }
                }
                .buttonStyle(.plain)
                Spacer()
                if item.isLoading {
                    ProgressView()
                } else {
                    Menu {
                        Button("刷新", systemImage: "arrow.clockwise", action: onRefresh)
                        Button("删除软件源", systemImage: "trash", role: .destructive, action: onRemove)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .imageScale(.large)
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            if let subtitle = item.source?.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if let message = item.source?.description, !message.isEmpty {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            } else if item.source == nil, let host = item.url.host {
                Text(host)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            
            if let error = item.error {
                VStack(alignment: .leading, spacing: 6) {
                    Text("加载失败")
                        .font(.subheadline)
                        .bold()
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("刷新", action: onRefresh)
                        .font(.footnote)
                }
                .padding()
                .background(
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color(uiColor: UIColor.secondarySystemBackground))
                )
            } else if let source = item.source, isExpanded || isFiltering {
                VStack(spacing: 12) {
                    ForEach(filteredApps[0..<min(50, filteredApps.count)]) { app in
                        LCSourceAppBanner(
                            app: app,
                            source: source,
                            installedVersion: installedVersions[app.bundleIdentifier.lowercased()],
                            installAction: { version in onInstall(app, version) }
                        )
                    }
                    if filteredApps.isEmpty {
                        if source.apps.isEmpty || isFiltering {
                            Text("没有找到 App")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if filteredApps.count > 50 {
                        Text("App 太多，只显示前 50 个，请用搜索缩小范围")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if item.isLoading {
                ProgressView("加载中…")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct LCSourceAppBanner: View {
    let app: AltStoreSourceApp
    let source: AltStoreSource
    let installedVersion: String?
    let installAction: (AltStoreSourceAppVersion?) -> Void
    
    @AppStorage("dynamicColors") private var dynamicColors = true
    @Environment(\.colorScheme) var colorScheme
    @State private var showDetail = false
    
    private var primaryColor: Color {
        guard dynamicColors else { return Color("FontColor") }
        return app.tintColor ?? source.tintColor ?? Color("FontColor")
    }
    
    private var textColor: Color {
        _ = colorScheme == .dark // trigger refresh
        let color = dynamicColors ? primaryColor : Color("FontColor")
        return color.readableTextColor()
    }
    
    private var backgroundColor: Color {
        dynamicColors ? primaryColor.opacity(0.5) : Color("AppBannerBG")
    }
    
    private var metadataText: String {
        guard let latest = app.latestVersion else {
            return ""
        }
        var parts = [latest.version]
        if let build = latest.buildVersion, !build.isEmpty {
            parts[0] += " (\(build))"
        }
        if let size = latest.size, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.joined(separator: " • ")
    }
    
    private var installTitle: String {
        if let latest = app.latestVersion, !latest.hasDownloadURL {
            return "lc.sources.unlock".loc
        }
        guard let installedVersion, let latest = app.latestVersion else {
            return "lc.common.install".loc
        }
        switch AltStoreSourceLoader.compareVersions(latest.version, installedVersion) {
        case .orderedDescending: return "更新"
        case .orderedSame: return "重装"
        case .orderedAscending: return "lc.common.install".loc
        }
    }

    private func versionLabel(_ version: AltStoreSourceAppVersion) -> String {
        var parts = [version.version]
        if let build = version.buildVersion, !build.isEmpty {
            parts.append("(\(build))")
        }
        if let size = version.size, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        if let reason = version.nonInstallableReason {
            parts.append(reason)
        }
        return parts.joined(separator: " • ")
    }

    private var subtitleText: String {
        if let subtitle = app.subtitle, !subtitle.isEmpty {
            return subtitle
        }
        if let developer = app.developerName, !developer.isEmpty {
            return developer
        }
        return ""
    }
    
    private var installLabel: some View {
        Text(installTitle)
            .bold()
            .foregroundColor(.white)
            .lineLimit(1)
            .frame(height: 32)
            .minimumScaleFactor(0.1)
    }

    var body: some View {
        HStack {
            HStack(alignment: .center, spacing: 12) {
                SourceIconView(url: app.iconURL)
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.system(size: 16)).bold()
                        if app.isBeta {
                            Text("测试版".uppercased())
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.orange))
                        }
                    }
                    Text(metadataText)
                        .font(.system(size: 12))
                        .foregroundColor(textColor)
                        .lineLimit(1)
                    if !subtitleText.isEmpty {
                        Text(subtitleText)
                            .font(.system(size: 11))
                            .foregroundColor(textColor)
                            .lineLimit(1)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { showDetail = true }
            Spacer()
            Group {
                if app.versions.count > 1 {
                    Menu {
                        ForEach(app.versions) { version in
                            Button {
                                installAction(version)
                            } label: {
                                Label(versionLabel(version),
                                      systemImage: version.isDirectlyInstallable ? "arrow.down.circle" : "lock")
                            }
                            .disabled(!version.isDirectlyInstallable && version.hasDownloadURL)
                        }
                    } label: {
                        installLabel
                    }
                } else {
                    Button {
                        installAction(app.latestVersion)
                    } label: {
                        installLabel
                    }
                    .buttonStyle(BasicButtonStyle())
                }
            }
            .padding()
            .frame(idealWidth: 70)
            .frame(height: 32)
            .fixedSize()
            .background(
                Capsule().fill(dynamicColors ? primaryColor : Color("FontColor"))
            )
            .clipShape(Capsule())
        }
        .padding()
        .frame(height: 88)
        .background {
            RoundedRectangle(cornerSize: CGSize(width: 22, height: 22))
                .fill(backgroundColor)
        }
        .sheet(isPresented: $showDetail) {
            SourceAppDetailSheet(
                app: app,
                installTitle: installTitle,
                metadataText: metadataText,
                versionLabel: versionLabel,
                installAction: installAction
            )
        }
    }
}

/// Entry detail: icon, name, version/size and the full description
/// (versionDescription etc., line breaks preserved), with the same
/// install/unlock action as the list row.
private struct SourceAppDetailSheet: View {
    let app: AltStoreSourceApp
    let installTitle: String
    let metadataText: String
    let versionLabel: (AltStoreSourceAppVersion) -> String
    let installAction: (AltStoreSourceAppVersion?) -> Void

    @Environment(\.dismiss) private var dismiss

    /// Detail metadata: version/size, plus the bundle identifier only
    /// when the source provided a real one (not a synthesized
    /// `unknown.`/`github.` placeholder).
    private var detailMetadataText: String {
        let bundleId = app.bundleIdentifier
        guard !bundleId.isEmpty,
              !bundleId.hasPrefix("unknown."),
              !bundleId.hasPrefix("github.") else {
            return metadataText
        }
        return metadataText.isEmpty ? bundleId : metadataText + " • " + bundleId
    }

    private var detailText: String? {
        let text = app.latestVersion?.localizedDescription ?? app.description ?? app.subtitle
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 14) {
                        SourceIconView(url: app.iconURL)
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        VStack(alignment: .leading, spacing: 6) {
                            Text(app.name).font(.title3).bold()
                            Text(detailMetadataText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    if let detailText {
                        Text(detailText)
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if app.versions.count > 1 {
                        ForEach(app.versions) { version in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(versionLabel(version)).font(.subheadline)
                                    Spacer()
                                    Button(version.hasDownloadURL ? "lc.common.install".loc : "lc.sources.unlock".loc) {
                                        dismiss()
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                            installAction(version)
                                        }
                                    }
                                }
                                if let text = version.localizedDescription,
                                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                   text != detailText {
                                    Text(text).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } else {
                        Button(installTitle) {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                installAction(app.latestVersion)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding()
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.common.done".loc) { dismiss() }
                }
            }
        }
    }
}

private struct SourceIconView: View {
    let url: URL?
    
    var body: some View {
        if let url {
            AsyncImage(url: url) { phase in
                switch phase {
                case .empty:
                    placeholder
                case .success(let image):
                    image.resizable().scaledToFill()
                case .failure:
                    placeholder
                @unknown default:
                    placeholder
                }
            }
        } else {
            placeholder
        }
    }
    
    private var placeholder: some View {
        Image("DefaultIcon")
            .resizable()
            .scaledToFill()
    }
}

private struct UnlockContext: Identifiable {
    let item: AltStoreSourcesViewModel.SourceItem
    let app: AltStoreSourceApp
    var id: String { item.url.absoluteString + "|" + app.bundleIdentifier }
}

/// Locked/info entry sheet: entry description (authorization status
/// etc.), get-code entry point, and unlock-code redemption.
private struct UnlockSourceSheet: View {
    let item: AltStoreSourcesViewModel.SourceItem
    let app: AltStoreSourceApp
    let savedCode: String
    let onRedeemed: (String) -> Void
    let onClearCode: () -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("LCDeviceUDID", store: LCUtils.appGroupUserDefault) private var deviceUDID: String = ""
    @State private var code: String = ""
    @State private var isRedeeming = false
    @State private var errorMessage: String?

    private var detailText: String? {
        let text = app.latestVersion?.localizedDescription ?? app.description
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private var getCodeURL: URL? {
        item.source?.payURL ?? item.source?.unlockURL
    }

    /// Redeem endpoint taken from the source JSON's unlockURL, only
    /// when it actually looks like one (not a bare homepage link).
    private var redeemURL: URL? {
        guard let unlockURL = item.source?.unlockURL,
              AltStoreSourceLoader.isRedeemEndpoint(unlockURL) else { return nil }
        return unlockURL
    }

    var body: some View {
        NavigationView {
            Form {
                if let detailText {
                    Section {
                        Text(detailText)
                    }
                }
                Section {
                    TextField("lc.sources.deviceUDID".loc, text: $deviceUDID)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if redeemURL != nil {
                        TextField("lc.sources.unlockCode".loc, text: $code)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                }
                Section {
                    if let getCodeURL {
                        Button("lc.sources.getUnlockCode".loc) {
                            UIApplication.shared.open(getCodeURL)
                        }
                    }
                    if redeemURL != nil {
                        Button {
                            redeem()
                        } label: {
                            if isRedeeming {
                                ProgressView()
                            } else {
                                Text("lc.sources.unlock".loc)
                            }
                        }
                        .disabled(isRedeeming
                                  || deviceUDID.trimmingCharacters(in: .whitespaces).isEmpty
                                  || code.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if !savedCode.isEmpty {
                        Button("lc.sources.clearUnlockCode".loc, role: .destructive) {
                            code = ""
                            onClearCode()
                        }
                    }
                }
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.common.done".loc) { dismiss() }
                }
            }
            .alert("lc.common.error".loc, isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
            ) {
                Button("lc.common.ok".loc, role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear { code = savedCode }
        }
    }

    private func redeem() {
        guard let unlockURL = redeemURL else { return }
        let udid = deviceUDID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        isRedeeming = true
        Task {
            do {
                try await AltStoreSourceLoader.redeemUnlockCode(
                    unlockURL: unlockURL, udid: udid, code: trimmedCode)
                await MainActor.run {
                    isRedeeming = false
                    onRedeemed(trimmedCode)
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    isRedeeming = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
