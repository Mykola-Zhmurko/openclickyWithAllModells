//
//  LocalMLXAudioTTSClient.swift
//  cursor-buddy
//
//  Local mlx-audio OpenAI-compatible text-to-speech client.
//  POSTs `<base>/v1/audio/speech` and plays the returned WAV bytes via AVAudioPlayer.
//

import AVFoundation
import Foundation

nonisolated enum LocalMLXAudioEndpoint {
    static let defaultBaseURLString = AppBundleConfiguration.defaultLocalAudioBaseURL
    static let defaultTTSModelID = AppBundleConfiguration.defaultLocalAudioTTSModelID
    static let defaultSTTModelID = AppBundleConfiguration.defaultLocalAudioSTTModelID

    /// Validates and normalizes the local mlx-audio server base URL.
    /// Strips trailing slashes and an optional trailing `/v1` so endpoint builders
    /// always produce `<base>/v1/audio/speech`, `<base>/v1/audio/transcriptions`,
    /// and `<base>/v1/models`.
    static func normalizedBaseURL(from rawValue: String? = AppBundleConfiguration.localAudioBaseURL()) -> URL? {
        let trimmed = (rawValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var candidate = trimmed.isEmpty ? defaultBaseURLString : trimmed

        while candidate.hasSuffix("/") {
            candidate.removeLast()
        }
        if candidate.lowercased().hasSuffix("/v1") {
            candidate.removeLast(3)
            while candidate.hasSuffix("/") {
                candidate.removeLast()
            }
        }

        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }

        return URL(string: candidate)
    }

    static func speechURL(baseURL: URL) -> URL {
        baseURL
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
            .appendingPathComponent("speech", isDirectory: false)
    }

    static func transcriptionsURL(baseURL: URL) -> URL {
        baseURL
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("audio", isDirectory: true)
            .appendingPathComponent("transcriptions", isDirectory: false)
    }

    static func modelsURL(baseURL: URL) -> URL {
        baseURL
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("models", isDirectory: false)
    }

    static func extractServerErrorMessage(from data: Data, statusCode: Int) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorDict = json["error"] as? [String: Any],
               let message = errorDict["message"] as? String,
               !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "HTTP \(statusCode): \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
            if let detail = json["detail"] as? String,
               !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "HTTP \(statusCode): \(detail.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
            if let message = json["message"] as? String,
               !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "HTTP \(statusCode): \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
        }

        let rawText = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rawText.isEmpty {
            return "HTTP \(statusCode): \(String(rawText.prefix(500)))"
        }
        return "HTTP \(statusCode): Local mlx-audio server returned an error."
    }
}

nonisolated struct LocalMLXAudioTTSError: LocalizedError, CustomNSError {
    static var errorDomain: String { "LocalMLXAudioTTS" }
    static let httpFailureCode: Int = -102

    let code: Int
    let message: String

    var errorCode: Int { code }

    var errorDescription: String? { message }

    var errorUserInfo: [String: Any] {
        [NSLocalizedDescriptionKey: message]
    }
}

private nonisolated final class LocalMLXAudioPlayerDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    weak var owner: LocalMLXAudioTTSClient?

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let playerID = ObjectIdentifier(player)
        Task { @MainActor [weak owner] in
            owner?.handleAudioPlayerDidFinish(playerID: playerID, successfully: flag, decodeError: nil)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let playerID = ObjectIdentifier(player)
        Task { @MainActor [weak owner] in
            owner?.handleAudioPlayerDidFinish(
                playerID: playerID,
                successfully: false,
                decodeError: error
            )
        }
    }
}

@MainActor
final class LocalMLXAudioTTSClient: OpenClickyTTSClient {
    nonisolated static let streamSampleRate: Double = 24_000

    private let session: URLSession
    private let playerDelegate = LocalMLXAudioPlayerDelegate()

    private var activeAudioPlayer: AVAudioPlayer?
    private var activePlayerID: ObjectIdentifier?
    private var playbackContinuation: CheckedContinuation<Void, Error>?
    private var activeRequestTask: Task<(Data, Int, URL), Error>?
    private var playbackGeneration: UInt64 = 0
    private var isPlaybackActive = false

    // Optional streaming fallback engine (only created if beginStreamingResponse is called)
    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private weak var activeStreamingSession: StreamingTTSSession?

    var baseURLString: String {
        AppBundleConfiguration.localAudioBaseURL()
    }

    var modelID: String {
        AppBundleConfiguration.localAudioTTSModelID()
    }

    var optionalVoice: String? {
        AppBundleConfiguration.localAudioTTSVoice()
    }

    var voiceID: String {
        let voice = optionalVoice ?? ""
        return voice.isEmpty ? modelID : "\(modelID)|\(voice)"
    }

    var isPlaying: Bool {
        if let activeAudioPlayer, activeAudioPlayer.isPlaying {
            return true
        }
        if isPlaybackActive {
            return true
        }
        if let playerNode, playerNode.engine != nil, playerNode.isPlaying {
            return true
        }
        return false
    }

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 180
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
        self.playerDelegate.owner = self
    }

    func updateConfiguration(apiKey: String?, voiceID: String) {
        // Local mlx-audio reads live settings from AppBundleConfiguration and needs no API key.
    }

    func warmUpConnection() {
        // Intentionally a no-op: never eagerly hit the local server or load models at startup.
    }

    func stopPlayback() {
        playbackGeneration &+= 1
        activeStreamingSession?.cancel()
        activeStreamingSession = nil
        activeRequestTask?.cancel()
        activeRequestTask = nil

        if let activeAudioPlayer {
            activeAudioPlayer.delegate = nil
            if activeAudioPlayer.isPlaying {
                activeAudioPlayer.stop()
            }
        }
        activeAudioPlayer = nil
        activePlayerID = nil
        isPlaybackActive = false

        if let continuation = playbackContinuation {
            playbackContinuation = nil
            continuation.resume(throwing: CancellationError())
        }

        if let playerNode {
            TTSStreamingPlaybackEngine.stopPlayerIfAttached(playerNode)
        }
        playerNode = nil
        audioEngine?.stop()
        audioEngine = nil
    }

    func speakText(
        _ text: String,
        waitUntilFinished: Bool = true,
        onPlaybackStarted: (() -> Void)? = nil
    ) async throws {
        _ = try await speakTextWithDiagnostics(
            text,
            waitUntilFinished: waitUntilFinished,
            onPlaybackStarted: onPlaybackStarted
        )
    }

    @discardableResult
    func speakTextWithDiagnostics(
        _ text: String,
        waitUntilFinished: Bool = true,
        onPlaybackStarted: (() -> Void)? = nil
    ) async throws -> (endpointURL: URL, modelID: String, statusCode: Int) {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            let fallbackURL = LocalMLXAudioEndpoint.normalizedBaseURL()
                .map(LocalMLXAudioEndpoint.speechURL(baseURL:))
                ?? URL(string: "http://127.0.0.1:8010/v1/audio/speech")!
            return (fallbackURL, modelID, 200)
        }

        stopPlayback()
        let generation = playbackGeneration
        let resolvedModelID = modelID
        let resolvedVoice = optionalVoice
        let resolvedBaseURL = baseURLString

        let fetchTask = Task<(Data, Int, URL), Error> { [session] in
            try await Self.requestSpeechWAV(
                text: trimmedText,
                baseURLString: resolvedBaseURL,
                modelID: resolvedModelID,
                voice: resolvedVoice,
                session: session
            )
        }
        activeRequestTask = fetchTask

        let wavData: Data
        let statusCode: Int
        let endpointURL: URL
        do {
            (wavData, statusCode, endpointURL) = try await withTaskCancellationHandler {
                try await fetchTask.value
            } onCancel: {
                fetchTask.cancel()
            }
        } catch {
            if activeRequestTask != nil, playbackGeneration == generation {
                activeRequestTask = nil
            }
            if Task.isCancelled || Self.isCancellationError(error) {
                throw CancellationError()
            }
            throw error
        }

        guard playbackGeneration == generation, !Task.isCancelled else {
            throw CancellationError()
        }
        activeRequestTask = nil

        let player: AVAudioPlayer
        do {
            player = try AVAudioPlayer(data: wavData)
        } catch {
            throw LocalMLXAudioTTSError(
                code: -106,
                message: "Local mlx-audio returned invalid WAV audio: \(error.localizedDescription)"
            )
        }

        player.delegate = playerDelegate
        player.volume = Float(AppBundleConfiguration.voicePlaybackVolume())
        _ = player.prepareToPlay()
        guard player.play() else {
            throw LocalMLXAudioTTSError(
                code: -107,
                message: "AVAudioPlayer could not start playback for local mlx-audio WAV."
            )
        }

        activeAudioPlayer = player
        activePlayerID = ObjectIdentifier(player)
        isPlaybackActive = true
        onPlaybackStarted?()

        if !waitUntilFinished {
            return (endpointURL, resolvedModelID, statusCode)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard self.playbackGeneration == generation,
                      !Task.isCancelled,
                      self.activePlayerID == ObjectIdentifier(player) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.playbackContinuation = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                self.stopPlayback()
            }
        }

        return (endpointURL, resolvedModelID, statusCode)
    }

    func testConnection(sampleText: String = "Local audio test.") async -> Result<String, Error> {
        do {
            let result = try await speakTextWithDiagnostics(
                sampleText,
                waitUntilFinished: true,
                onPlaybackStarted: nil
            )
            return .success("OK (HTTP \(result.statusCode)) — \(result.endpointURL.absoluteString) [\(result.modelID)]")
        } catch {
            return .failure(error)
        }
    }

    fileprivate func handleAudioPlayerDidFinish(
        playerID: ObjectIdentifier,
        successfully: Bool,
        decodeError: Error?
    ) {
        guard activePlayerID == playerID else { return }
        activeAudioPlayer?.delegate = nil
        activeAudioPlayer = nil
        activePlayerID = nil
        isPlaybackActive = false

        guard let continuation = playbackContinuation else { return }
        playbackContinuation = nil

        if let decodeError {
            continuation.resume(throwing: LocalMLXAudioTTSError(
                code: -108,
                message: "WAV playback decode error: \(decodeError.localizedDescription)"
            ))
        } else if !successfully {
            continuation.resume(throwing: LocalMLXAudioTTSError(
                code: -109,
                message: "WAV playback did not finish cleanly."
            ))
        } else {
            continuation.resume()
        }
    }

    // MARK: - OpenClickyTTSClient streaming conformance

    func beginStreamingResponse(onPlaybackStarted: @escaping @MainActor () -> Void) -> StreamingTTSSession {
        stopPlayback()
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let streamFormat = TTSStreamingPlaybackEngine.makeStreamFormat(sampleRate: Self.streamSampleRate) else {
            return StreamingTTSSession(
                fetchSamples: { [weak self] text in
                    guard let self else { throw CancellationError() }
                    return try await self.fetchSentenceSamples(text)
                },
                playerNode: nil,
                format: nil,
                sampleRate: Self.streamSampleRate,
                onPlaybackStarted: onPlaybackStarted
            )
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: streamFormat)
        do {
            try engine.start()
        } catch {
            return StreamingTTSSession(
                fetchSamples: { [weak self] text in
                    guard let self else { throw CancellationError() }
                    return try await self.fetchSentenceSamples(text)
                },
                playerNode: nil,
                format: nil,
                sampleRate: Self.streamSampleRate,
                onPlaybackStarted: onPlaybackStarted
            )
        }
        self.audioEngine = engine
        self.playerNode = player
        let streaming = StreamingTTSSession(
            fetchSamples: { [weak self] text in
                guard let self else { throw CancellationError() }
                return try await self.fetchSentenceSamples(text)
            },
            playerNode: player,
            format: streamFormat,
            sampleRate: Self.streamSampleRate,
            onPlaybackStarted: onPlaybackStarted
        )
        self.activeStreamingSession = streaming
        return streaming
    }

    func fetchSentenceSamples(_ text: String) async throws -> [Int16] {
        let (wavData, _, _) = try await Self.requestSpeechWAV(
            text: text,
            baseURLString: baseURLString,
            modelID: modelID,
            voice: optionalVoice,
            session: session
        )
        return try Self.decodeWAVToPCM16Samples(wavData, targetSampleRate: Self.streamSampleRate)
    }

    // MARK: - HTTP & WAV helpers

    nonisolated private static func requestSpeechWAV(
        text: String,
        baseURLString: String,
        modelID: String,
        voice: String?,
        session: URLSession
    ) async throws -> (Data, Int, URL) {
        guard let baseURL = LocalMLXAudioEndpoint.normalizedBaseURL(from: baseURLString) else {
            throw LocalMLXAudioTTSError(
                code: -100,
                message: "Invalid local audio base URL: \(baseURLString)"
            )
        }
        let trimmedModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModelID.isEmpty else {
            throw LocalMLXAudioTTSError(
                code: -101,
                message: "Local TTS model ID is empty."
            )
        }

        let endpointURL = LocalMLXAudioEndpoint.speechURL(baseURL: baseURL)
        var payload: [String: Any] = [
            "model": trimmedModelID,
            "input": text,
            "speed": 1.0
        ]
        if let trimmedVoice = voice?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedVoice.isEmpty {
            payload["voice"] = trimmedVoice
        }

        let requestBody = try JSONSerialization.data(withJSONObject: payload)
        let makeRequest: () -> URLRequest = {
            var request = URLRequest(url: endpointURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("audio/wav", forHTTPHeaderField: "Accept")
            request.httpBody = requestBody
            return request
        }

        let responsePair: (Data, URLResponse)
        do {
            responsePair = try await session.data(for: makeRequest())
        } catch {
            if Task.isCancelled || isCancellationError(error) {
                throw CancellationError()
            }
            if let retryCode = retryableClosedConnectionErrorCode(for: error) {
                print("[LocalMLXAudio TTS] POST \(endpointURL.absoluteString) model=\(trimmedModelID) failed with error \(retryCode) (\(error.localizedDescription)); retrying once after 1s.")
                logTTSEvent(
                    event: "voice.local_mlx_audio.tts_retry",
                    endpointURL: endpointURL,
                    modelID: trimmedModelID,
                    statusCode: nil,
                    errorMessage: "error \(retryCode): \(error.localizedDescription)"
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled {
                    throw CancellationError()
                }
                do {
                    responsePair = try await session.data(for: makeRequest())
                } catch let retryError {
                    if Task.isCancelled || isCancellationError(retryError) {
                        throw CancellationError()
                    }
                    if let secondClosedCode = retryableClosedConnectionErrorCode(for: retryError) {
                        let message = "Local mlx-audio TTS request failed (\(endpointURL.absoluteString)): the server accepted the connection but closed it without a valid HTTP answer (error \(secondClosedCode))."
                        print("[LocalMLXAudio TTS] POST \(endpointURL.absoluteString) model=\(trimmedModelID) failed: \(message)")
                        logTTSEvent(
                            event: "voice.local_mlx_audio.tts_failed",
                            endpointURL: endpointURL,
                            modelID: trimmedModelID,
                            statusCode: nil,
                            errorMessage: message
                        )
                        throw LocalMLXAudioTTSError(
                            code: LocalMLXAudioTTSError.httpFailureCode,
                            message: message
                        )
                    }
                    print("[LocalMLXAudio TTS] POST \(endpointURL.absoluteString) model=\(trimmedModelID) failed: \(retryError.localizedDescription)")
                    logTTSEvent(
                        event: "voice.local_mlx_audio.tts_failed",
                        endpointURL: endpointURL,
                        modelID: trimmedModelID,
                        statusCode: nil,
                        errorMessage: retryError.localizedDescription
                    )
                    throw LocalMLXAudioTTSError(
                        code: LocalMLXAudioTTSError.httpFailureCode,
                        message: "Local mlx-audio TTS request failed (\(endpointURL.absoluteString)): \(retryError.localizedDescription)"
                    )
                }
            } else {
                print("[LocalMLXAudio TTS] POST \(endpointURL.absoluteString) model=\(trimmedModelID) failed: \(error.localizedDescription)")
                logTTSEvent(
                    event: "voice.local_mlx_audio.tts_failed",
                    endpointURL: endpointURL,
                    modelID: trimmedModelID,
                    statusCode: nil,
                    errorMessage: error.localizedDescription
                )
                throw LocalMLXAudioTTSError(
                    code: LocalMLXAudioTTSError.httpFailureCode,
                    message: "Local mlx-audio TTS request failed (\(endpointURL.absoluteString)): \(error.localizedDescription)"
                )
            }
        }
        let (data, response) = responsePair

        guard let httpResponse = response as? HTTPURLResponse else {
            throw LocalMLXAudioTTSError(
                code: -103,
                message: "Local mlx-audio TTS returned an invalid HTTP response."
            )
        }

        print("[LocalMLXAudio TTS] POST \(endpointURL.absoluteString) model=\(trimmedModelID) status=\(httpResponse.statusCode) bytes=\(data.count)")
        logTTSEvent(
            event: (200...299).contains(httpResponse.statusCode)
                ? "voice.local_mlx_audio.tts_response"
                : "voice.local_mlx_audio.tts_http_error",
            endpointURL: endpointURL,
            modelID: trimmedModelID,
            statusCode: httpResponse.statusCode,
            errorMessage: (200...299).contains(httpResponse.statusCode)
                ? nil
                : LocalMLXAudioEndpoint.extractServerErrorMessage(from: data, statusCode: httpResponse.statusCode)
        )

        guard (200...299).contains(httpResponse.statusCode) else {
            throw LocalMLXAudioTTSError(
                code: httpResponse.statusCode,
                message: LocalMLXAudioEndpoint.extractServerErrorMessage(from: data, statusCode: httpResponse.statusCode)
            )
        }

        guard !data.isEmpty else {
            throw LocalMLXAudioTTSError(
                code: -104,
                message: "Local mlx-audio TTS returned empty WAV audio."
            )
        }

        return (data, httpResponse.statusCode, endpointURL)
    }

    nonisolated private static func logTTSEvent(
        event: String,
        endpointURL: URL,
        modelID: String,
        statusCode: Int?,
        errorMessage: String?
    ) {
        let urlString = endpointURL.absoluteString
        Task { @MainActor in
            var fields: [String: Any] = [
                "url": urlString,
                "model": modelID
            ]
            if let statusCode {
                fields["httpStatus"] = statusCode
            }
            if let errorMessage {
                fields["error"] = errorMessage
            }
            OpenClickyMessageLogStore.shared.append(
                lane: "voice",
                direction: "outgoing",
                event: event,
                fields: fields
            )
        }
    }

    nonisolated private static func decodeWAVToPCM16Samples(
        _ wavData: Data,
        targetSampleRate: Double
    ) throws -> [Int16] {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("openclicky-tts-\(UUID().uuidString).wav")
        try wavData.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let audioFile = try AVAudioFile(forReading: tempURL)
        let inputFormat = audioFile.processingFormat
        let frameCount = AVAudioFrameCount(audioFile.length)
        guard frameCount > 0,
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frameCount) else {
            return []
        }
        try audioFile.read(into: inputBuffer)

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw LocalMLXAudioTTSError(code: -105, message: "Could not initialize WAV PCM converter.")
        }

        let ratio = targetSampleRate / inputFormat.sampleRate
        let outputCapacity = AVAudioFrameCount((Double(inputBuffer.frameLength) * ratio).rounded(.up) + 64)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            return []
        }

        var providedInput = false
        var conversionError: NSError?
        converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if providedInput {
                outStatus.pointee = .endOfStream
                return nil
            }
            providedInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        if let conversionError {
            throw conversionError
        }

        let sampleCount = Int(outputBuffer.frameLength)
        guard sampleCount > 0, let channelPointer = outputBuffer.int16ChannelData?[0] else {
            return []
        }
        return Array(UnsafeBufferPointer(start: channelPointer, count: sampleCount))
    }

    nonisolated private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    nonisolated private static func retryableClosedConnectionErrorCode(for error: Error) -> Int? {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return nil }
        if nsError.code == NSURLErrorCannotParseResponse || nsError.code == NSURLErrorNetworkConnectionLost {
            return nsError.code
        }
        return nil
    }
}
