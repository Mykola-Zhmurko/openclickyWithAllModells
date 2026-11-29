//
//  LocalMLXAudioTranscriptionProvider.swift
//  cursor-buddy
//
//  Local mlx-audio OpenAI-compatible speech-to-text provider.
//  Writes captured microphone audio as 16 kHz mono WAV to a temp file and POSTs
//  multipart/form-data to `<base>/v1/audio/transcriptions`.
//

import AVFoundation
import Foundation
import OCAudioCore

private nonisolated struct LocalMLXAudioTranscriptionResponse: Decodable {
    let text: String
}

nonisolated struct LocalMLXAudioTranscriptionProviderError: LocalizedError, CustomNSError {
    static var errorDomain: String { "LocalMLXAudioSTT" }

    let code: Int
    let message: String

    init(code: Int = -1, message: String) {
        self.code = code
        self.message = message
    }

    var errorCode: Int { code }

    var errorDescription: String? { message }

    var errorUserInfo: [String: Any] {
        [NSLocalizedDescriptionKey: message]
    }
}

final class LocalMLXAudioTranscriptionProvider: BuddyTranscriptionProvider {
    let displayName = "Lokal (mlx-audio)"
    let requiresSpeechRecognitionPermission = false
    let shouldStartAudioCaptureBeforeProviderReady = true

    private var baseURLString: String {
        AppBundleConfiguration.localAudioBaseURL()
    }

    private var modelID: String {
        AppBundleConfiguration.localAudioSTTModelID()
    }

    var isConfigured: Bool {
        LocalMLXAudioEndpoint.normalizedBaseURL(from: baseURLString) != nil
            && !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var unavailableExplanation: String? {
        if LocalMLXAudioEndpoint.normalizedBaseURL(from: baseURLString) == nil {
            return "Invalid local mlx-audio base URL: \(baseURLString)"
        }
        if modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Local STT model ID is empty. Configure it in Settings."
        }
        return nil
    }

    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession {
        guard let baseURL = LocalMLXAudioEndpoint.normalizedBaseURL(from: baseURLString) else {
            throw LocalMLXAudioTranscriptionProviderError(
                code: -200,
                message: "Invalid local mlx-audio base URL: \(baseURLString)"
            )
        }
        let resolvedModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedModelID.isEmpty else {
            throw LocalMLXAudioTranscriptionProviderError(
                code: -201,
                message: "Local STT model ID is empty. Configure it in Settings."
            )
        }

        return LocalMLXAudioTranscriptionSession(
            baseURL: baseURL,
            modelID: resolvedModelID,
            onTranscriptUpdate: onTranscriptUpdate,
            onFinalTranscriptReady: onFinalTranscriptReady,
            onError: onError
        )
    }

    /// Tests the local mlx-audio STT endpoint by writing a short 16 kHz mono WAV
    /// temp file and POSTing it to `/v1/audio/transcriptions` with the configured model.
    static func testConnection() async -> Result<String, Error> {
        let baseURLString = AppBundleConfiguration.localAudioBaseURL()
        guard let baseURL = LocalMLXAudioEndpoint.normalizedBaseURL(from: baseURLString) else {
            return .failure(LocalMLXAudioTranscriptionProviderError(
                code: -200,
                message: "Invalid local mlx-audio base URL: \(baseURLString)"
            ))
        }
        let resolvedModelID = AppBundleConfiguration.localAudioSTTModelID()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedModelID.isEmpty else {
            return .failure(LocalMLXAudioTranscriptionProviderError(
                code: -201,
                message: "Local STT model ID is empty."
            ))
        }

        // 0.5 seconds of 16 kHz mono 16-bit PCM silence (8,000 samples = 16,000 bytes).
        let silentPCM = Data(count: 16_000)
        let wavData = BuddyWAVFileBuilder.buildWAVData(
            fromPCM16MonoAudio: silentPCM,
            sampleRate: 16_000
        )
        let tempFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("openclicky-stt-test-\(UUID().uuidString).wav")

        do {
            try wavData.write(to: tempFileURL, options: .atomic)
        } catch {
            return .failure(LocalMLXAudioTranscriptionProviderError(
                code: -202,
                message: "Could not write test WAV file: \(error.localizedDescription)"
            ))
        }
        defer { try? FileManager.default.removeItem(at: tempFileURL) }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        do {
            let result = try await transcribeWAVFile(
                at: tempFileURL,
                baseURL: baseURL,
                modelID: resolvedModelID,
                urlSession: session
            )
            let transcriptSummary = result.text.isEmpty ? "(empty silence transcript)" : "\"\(result.text)\""
            return .success("OK (HTTP \(result.statusCode)) — \(result.endpointURL.absoluteString) [\(resolvedModelID)] \(transcriptSummary)")
        } catch {
            return .failure(error)
        }
    }

    nonisolated static func transcribeWAVFile(
        at wavFileURL: URL,
        baseURL: URL,
        modelID: String,
        urlSession: URLSession
    ) async throws -> (text: String, statusCode: Int, endpointURL: URL) {
        let wavAudioData = try Data(contentsOf: wavFileURL)
        let endpointURL = LocalMLXAudioEndpoint.transcriptionsURL(baseURL: baseURL)
        let boundary = "Boundary-\(UUID().uuidString)"

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = makeMultipartRequestBody(
            boundary: boundary,
            modelID: modelID,
            wavAudioData: wavAudioData,
            filename: wavFileURL.lastPathComponent
        )

        let responseData: Data
        let response: URLResponse
        do {
            (responseData, response) = try await urlSession.data(for: request)
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            print("[LocalMLXAudio STT] POST \(endpointURL.absoluteString) model=\(modelID) failed: \(error.localizedDescription)")
            logSTTEvent(
                event: "voice.local_mlx_audio.stt_failed",
                endpointURL: endpointURL,
                modelID: modelID,
                statusCode: nil,
                errorMessage: error.localizedDescription
            )
            throw LocalMLXAudioTranscriptionProviderError(
                code: -203,
                message: "Local mlx-audio STT request failed (\(endpointURL.absoluteString)): \(error.localizedDescription)"
            )
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw LocalMLXAudioTranscriptionProviderError(
                code: -204,
                message: "Local mlx-audio STT returned an invalid HTTP response."
            )
        }

        print("[LocalMLXAudio STT] POST \(endpointURL.absoluteString) model=\(modelID) status=\(httpResponse.statusCode) bytes=\(wavAudioData.count)")
        logSTTEvent(
            event: (200...299).contains(httpResponse.statusCode)
                ? "voice.local_mlx_audio.stt_response"
                : "voice.local_mlx_audio.stt_http_error",
            endpointURL: endpointURL,
            modelID: modelID,
            statusCode: httpResponse.statusCode,
            errorMessage: (200...299).contains(httpResponse.statusCode)
                ? nil
                : LocalMLXAudioEndpoint.extractServerErrorMessage(from: responseData, statusCode: httpResponse.statusCode)
        )

        guard (200...299).contains(httpResponse.statusCode) else {
            throw LocalMLXAudioTranscriptionProviderError(
                code: httpResponse.statusCode,
                message: LocalMLXAudioEndpoint.extractServerErrorMessage(from: responseData, statusCode: httpResponse.statusCode)
            )
        }

        if let decoded = try? JSONDecoder().decode(LocalMLXAudioTranscriptionResponse.self, from: responseData) {
            return (
                decoded.text.trimmingCharacters(in: .whitespacesAndNewlines),
                httpResponse.statusCode,
                endpointURL
            )
        }

        let fallbackText = String(data: responseData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (fallbackText, httpResponse.statusCode, endpointURL)
    }

    nonisolated private static func makeMultipartRequestBody(
        boundary: String,
        modelID: String,
        wavAudioData: Data,
        filename: String
    ) -> Data {
        var body = Data()
        body.appendMLXString("--\(boundary)\r\n")
        body.appendMLXString("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
        body.appendMLXString("\(modelID)\r\n")

        body.appendMLXString("--\(boundary)\r\n")
        body.appendMLXString("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n")
        body.appendMLXString("Content-Type: audio/wav\r\n\r\n")
        body.append(wavAudioData)
        body.appendMLXString("\r\n")
        body.appendMLXString("--\(boundary)--\r\n")
        return body
    }

    nonisolated private static func logSTTEvent(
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
}

private final class LocalMLXAudioTranscriptionSession: BuddyStreamingTranscriptionSession {
    let finalTranscriptFallbackDelaySeconds: TimeInterval = 20.0

    private static let targetSampleRate = 16_000

    private let baseURL: URL
    private let modelID: String
    private let onTranscriptUpdate: (String) -> Void
    private let onFinalTranscriptReady: (String) -> Void
    private let onError: (Error) -> Void

    private let stateQueue = DispatchQueue(label: "com.openclicky.localmlxaudio.transcription")
    private let audioPCM16Converter = BuddyPCM16AudioConverter(
        targetSampleRate: Double(targetSampleRate)
    )
    private let urlSession: URLSession

    private var bufferedPCM16AudioData = Data()
    private var hasRequestedFinalTranscript = false
    private var hasDeliveredFinalTranscript = false
    private var isCancelled = false
    private var transcriptionUploadTask: Task<Void, Never>?

    init(
        baseURL: URL,
        modelID: String,
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        self.baseURL = baseURL
        self.modelID = modelID
        self.onTranscriptUpdate = onTranscriptUpdate
        self.onFinalTranscriptReady = onFinalTranscriptReady
        self.onError = onError

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 120
        configuration.waitsForConnectivity = false
        self.urlSession = URLSession(configuration: configuration)
    }

    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer) {
        guard let pcm16Data = audioPCM16Converter.convertToPCM16Data(from: audioBuffer),
              !pcm16Data.isEmpty else {
            return
        }

        stateQueue.async {
            guard !self.hasRequestedFinalTranscript, !self.isCancelled else { return }
            self.bufferedPCM16AudioData.append(pcm16Data)
        }
    }

    func requestFinalTranscript() {
        stateQueue.async {
            guard !self.hasRequestedFinalTranscript, !self.isCancelled else { return }
            self.hasRequestedFinalTranscript = true

            let capturedPCM16Data = self.bufferedPCM16AudioData
            self.transcriptionUploadTask = Task { [weak self = self] in
                await self?.transcribeBufferedAudio(capturedPCM16Data)
            }
        }
    }

    func cancel() {
        stateQueue.async {
            self.isCancelled = true
            self.bufferedPCM16AudioData.removeAll(keepingCapacity: false)
        }

        transcriptionUploadTask?.cancel()
        urlSession.invalidateAndCancel()
    }

    private func transcribeBufferedAudio(_ bufferedPCM16AudioData: Data) async {
        guard !Task.isCancelled else { return }

        let shouldSkip = stateQueue.sync {
            isCancelled || bufferedPCM16AudioData.isEmpty
        }
        if shouldSkip {
            deliverFinalTranscript("")
            return
        }

        let wavAudioData = BuddyWAVFileBuilder.buildWAVData(
            fromPCM16MonoAudio: bufferedPCM16AudioData,
            sampleRate: Self.targetSampleRate
        )
        let tempFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("openclicky-stt-\(UUID().uuidString).wav")

        do {
            try wavAudioData.write(to: tempFileURL, options: .atomic)
        } catch {
            guard !stateQueue.sync(execute: { isCancelled }) else { return }
            onError(LocalMLXAudioTranscriptionProviderError(
                code: -205,
                message: "Could not write temporary WAV recording: \(error.localizedDescription)"
            ))
            return
        }
        defer { try? FileManager.default.removeItem(at: tempFileURL) }

        do {
            let result = try await LocalMLXAudioTranscriptionProvider.transcribeWAVFile(
                at: tempFileURL,
                baseURL: baseURL,
                modelID: modelID,
                urlSession: urlSession
            )
            guard !stateQueue.sync(execute: { isCancelled }) else { return }

            if !result.text.isEmpty {
                onTranscriptUpdate(result.text)
            }
            deliverFinalTranscript(result.text)
        } catch {
            guard !stateQueue.sync(execute: { isCancelled }) else { return }
            onError(error)
        }
    }

    private func deliverFinalTranscript(_ transcriptText: String) {
        guard !hasDeliveredFinalTranscript else { return }
        hasDeliveredFinalTranscript = true
        onFinalTranscriptReady(transcriptText)
    }

    deinit {
        transcriptionUploadTask?.cancel()
        urlSession.invalidateAndCancel()
    }
}

private extension Data {
    nonisolated mutating func appendMLXString(_ string: String) {
        append(Data(string.utf8))
    }
}
