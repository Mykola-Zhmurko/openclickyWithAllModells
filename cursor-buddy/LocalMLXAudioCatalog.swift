//
//  LocalMLXAudioCatalog.swift
//  cursor-buddy
//
//  Discovers local mlx-audio models (resident on server and downloaded in the
//  Hugging Face cache) and per-model TTS voices for the Settings dropdowns.
//

import Foundation

private nonisolated struct LocalMLXAudioModelsResponse: Decodable {
    let data: [LocalMLXAudioModelEntry]?
}

private nonisolated struct LocalMLXAudioModelEntry: Decodable {
    let id: String?
}

private nonisolated struct LocalMLXAudioVoicesResponse: Decodable {
    let data: [LocalMLXAudioVoiceEntry]?
}

private nonisolated struct LocalMLXAudioVoiceEntry: Decodable {
    let resolvedID: String?

    private nonisolated enum CodingKeys: String, CodingKey {
        case id
        case name
    }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            if let id = try? container.decodeIfPresent(String.self, forKey: .id)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !id.isEmpty {
                resolvedID = id
                return
            }
            if let name = try? container.decodeIfPresent(String.self, forKey: .name)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                resolvedID = name
                return
            }
            resolvedID = nil
        } else if let container = try? decoder.singleValueContainer(),
                  let raw = try? container.decode(String.self) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedID = trimmed.isEmpty ? nil : trimmed
        } else {
            resolvedID = nil
        }
    }
}

nonisolated enum LocalMLXAudioCatalog {
    private static let requestTimeoutSeconds: TimeInterval = 5

    private static let ttsKeywords: [String] = [
        "tts", "kokoro", "dia", "chatterbox", "csm", "soprano", "orpheus"
    ]

    private static let sttKeywords: [String] = [
        "whisper", "parakeet", "asr", "voxtral", "wav2vec", "sensevoice"
    ]

    private static let tokenOnlyKeywords: Set<String> = ["dia", "csm"]

    // Qwen3-TTS CustomVoice speakers (Vivian…Sohee): https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice, checked 28.11.2026.
    private static let qwen3CustomVoiceSpeakers: [String] = [
        "Vivian", "Serena", "Uncle_Fu", "Dylan", "Eric", "Ryan", "Aiden", "Ono_Anna", "Sohee"
    ]

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeoutSeconds
        configuration.timeoutIntervalForResource = requestTimeoutSeconds
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// Fetches models currently exposed by the local mlx-audio server (`GET /v1/models`).
    static func residentModelIDs() async -> [String] {
        await fetchResidentModels().ids
    }

    /// Scans local Hugging Face hub cache directories for downloaded models (`models--<org>--<name>`).
    static func onDiskModelIDs() -> [String] {
        let fileManager = FileManager.default
        var discovered: [String] = []

        for directoryURL in huggingFaceHubDirectories() {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  let entries = try? fileManager.contentsOfDirectory(
                      at: directoryURL,
                      includingPropertiesForKeys: [.isDirectoryKey],
                      options: [.skipsHiddenFiles]
                  ) else {
                continue
            }

            for entry in entries {
                guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                      let modelID = modelID(fromCacheDirectoryName: entry.lastPathComponent) else {
                    continue
                }
                discovered.append(modelID)
            }
        }

        return sortedUnique(discovered)
    }

    /// Merges server-resident models and on-disk Hugging Face cache models.
    static func modelIDs() async -> (ids: [String], serverReachable: Bool) {
        let resident = await fetchResidentModels()
        let onDisk = onDiskModelIDs()
        return (
            ids: sortedUnique(resident.ids + onDisk),
            serverReachable: resident.reachable
        )
    }

    /// Returns true if the model ID matches TTS keywords or cannot be classified as STT-only.
    static func supportsTTS(_ id: String) -> Bool {
        let matchesTTS = matchesAnyKeyword(in: id, keywords: ttsKeywords)
        let matchesSTT = matchesAnyKeyword(in: id, keywords: sttKeywords)
        return matchesTTS || !matchesSTT
    }

    /// Returns true if the model ID matches STT keywords or cannot be classified as TTS-only.
    static func supportsSTT(_ id: String) -> Bool {
        let matchesTTS = matchesAnyKeyword(in: id, keywords: ttsKeywords)
        let matchesSTT = matchesAnyKeyword(in: id, keywords: sttKeywords)
        return matchesSTT || !matchesTTS
    }

    /// Fetches voices for a TTS model (`GET /v1/audio/voices?model=<id>`), falling back to
    /// documented speakers for Qwen3-TTS CustomVoice models when unavailable.
    static func voiceIDs(forModel modelID: String) async -> [String] {
        let trimmedModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)

        if let endpointURL = voicesURL(forModel: trimmedModelID) {
            var request = URLRequest(url: endpointURL)
            request.httpMethod = "GET"
            request.timeoutInterval = requestTimeoutSeconds
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            if let (data, response) = try? await session.data(for: request),
               let httpResponse = response as? HTTPURLResponse,
               (200...299).contains(httpResponse.statusCode),
               let decoded = try? JSONDecoder().decode(LocalMLXAudioVoicesResponse.self, from: data),
               let entries = decoded.data {
                let voices = sortedUnique(entries.compactMap(\.resolvedID))
                if !voices.isEmpty {
                    return voices
                }
            }
        }

        if isQwen3TTSCustomVoiceModel(trimmedModelID) {
            return qwen3CustomVoiceSpeakers
        }
        return []
    }

    // MARK: - Helpers

    private static func fetchResidentModels() async -> (ids: [String], reachable: Bool) {
        guard let baseURL = LocalMLXAudioEndpoint.normalizedBaseURL() else {
            return ([], false)
        }
        let endpointURL = LocalMLXAudioEndpoint.modelsURL(baseURL: baseURL)
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.timeoutInterval = requestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                return ([], false)
            }
            guard let decoded = try? JSONDecoder().decode(LocalMLXAudioModelsResponse.self, from: data),
                  let entries = decoded.data else {
                return ([], true)
            }
            return (sortedUnique(entries.compactMap(\.id)), true)
        } catch {
            return ([], false)
        }
    }

    private static func voicesURL(forModel modelID: String) -> URL? {
        guard let baseURL = LocalMLXAudioEndpoint.normalizedBaseURL() else {
            return nil
        }
        let baseVoicesURL = baseURL
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
            .appendingPathComponent("voices", isDirectory: false)
        var components = URLComponents(url: baseVoicesURL, resolvingAgainstBaseURL: false)
        if !modelID.isEmpty {
            components?.queryItems = [URLQueryItem(name: "model", value: modelID)]
        }
        return components?.url
    }

    private static func huggingFaceHubDirectories() -> [URL] {
        let environment = ProcessInfo.processInfo.environment
        let homeDirectory = FileManager.default.homeDirectoryForCurrentUser
        var candidates: [URL] = []

        if let hfHome = environment["HF_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hfHome.isEmpty {
            let expanded = (hfHome as NSString).expandingTildeInPath
            candidates.append(
                URL(fileURLWithPath: expanded, isDirectory: true)
                    .appendingPathComponent("hub", isDirectory: true)
            )
        }

        if let hubCache = environment["HUGGINGFACE_HUB_CACHE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hubCache.isEmpty {
            let expanded = (hubCache as NSString).expandingTildeInPath
            candidates.append(URL(fileURLWithPath: expanded, isDirectory: true))
        }

        candidates.append(
            homeDirectory
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Caches", isDirectory: true)
                .appendingPathComponent("huggingface", isDirectory: true)
                .appendingPathComponent("hub", isDirectory: true)
        )
        candidates.append(
            homeDirectory
                .appendingPathComponent(".cache", isDirectory: true)
                .appendingPathComponent("huggingface", isDirectory: true)
                .appendingPathComponent("hub", isDirectory: true)
        )

        var seenPaths = Set<String>()
        return candidates.filter { seenPaths.insert($0.standardizedFileURL.path).inserted }
    }

    private static func modelID(fromCacheDirectoryName directoryName: String) -> String? {
        let prefix = "models--"
        guard directoryName.hasPrefix(prefix) else { return nil }
        let remainder = directoryName.dropFirst(prefix.count)
        guard let separatorRange = remainder.range(of: "--") else { return nil }
        let organization = remainder[..<separatorRange.lowerBound]
        let modelName = remainder[separatorRange.upperBound...]
        guard !organization.isEmpty, !modelName.isEmpty else { return nil }
        return "\(organization)/\(modelName)"
    }

    private static func matchesAnyKeyword(in id: String, keywords: [String]) -> Bool {
        let lowercased = id.lowercased()
        let tokens = Set(
            lowercased
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )
        return keywords.contains { keyword in
            if tokenOnlyKeywords.contains(keyword) {
                return tokens.contains(keyword)
            }
            return lowercased.contains(keyword)
        }
    }

    private static func isQwen3TTSCustomVoiceModel(_ modelID: String) -> Bool {
        let lowercased = modelID.lowercased()
        return lowercased.contains("qwen3-tts") && lowercased.contains("customvoice")
    }

    private static func sortedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var unique: [String] = []
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            unique.append(trimmed)
        }
        return unique.sorted { lhs, rhs in
            let comparison = lhs.localizedCaseInsensitiveCompare(rhs)
            if comparison == .orderedSame {
                return lhs < rhs
            }
            return comparison == .orderedAscending
        }
    }
}
