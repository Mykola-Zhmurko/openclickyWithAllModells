//
//  BuddyTranscriptionProvider.swift
//  cursor-buddy
//
//  Shared protocol surface for voice transcription backends.
//

import AVFoundation
import Foundation

enum BuddyTranscriptionProviderID: String, CaseIterable, Identifiable {
    case localMLXAudio = "local_mlx_audio"
    case automatic = "automatic"
    case parakeet = "parakeet"
    case appleSpeech = "apple"
    case assemblyAI = "assemblyai"
    case deepgram = "deepgram"
    case openAI = "openai"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .localMLXAudio:
            return "Lokal (mlx-audio)"
        case .automatic:
            return "Automatic"
        case .parakeet:
            return "Parakeet"
        case .appleSpeech:
            return "Apple Speech"
        case .assemblyAI:
            return "AssemblyAI"
        case .deepgram:
            return "Deepgram"
        case .openAI:
            return "Whisper"
        }
    }

    var subtitle: String {
        switch self {
        case .localMLXAudio:
            return "Local mlx-audio server"
        case .automatic:
            return "Local-first"
        case .parakeet:
            return "Local Parakeet"
        case .appleSpeech:
            return "On-device Apple"
        case .assemblyAI:
            return "Streaming"
        case .deepgram:
            return "Streaming"
        case .openAI:
            return "OpenAI listening"
        }
    }
}

protocol BuddyStreamingTranscriptionSession: AnyObject {
    var finalTranscriptFallbackDelaySeconds: TimeInterval { get }
    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer)
    func requestFinalTranscript()
    func cancel()
}

protocol BuddyTranscriptionProvider {
    var displayName: String { get }
    var requiresSpeechRecognitionPermission: Bool { get }
    var shouldStartAudioCaptureBeforeProviderReady: Bool { get }
    var isConfigured: Bool { get }
    var unavailableExplanation: String? { get }

    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession
}

extension BuddyTranscriptionProvider {
    var shouldStartAudioCaptureBeforeProviderReady: Bool { true }
}

enum BuddyTranscriptionProviderFactory {
    nonisolated static let customEndpointMissingLocalSTTMessage = "Spracheingabe braucht einen lokalen STT-Anbieter; Text funktioniert."

    struct ProviderSelection {
        let requestedProviderID: BuddyTranscriptionProviderID
        let displayedProviderID: BuddyTranscriptionProviderID
        let provider: any BuddyTranscriptionProvider
    }

    static func makeDefaultProvider() -> any BuddyTranscriptionProvider {
        let selection = resolveProviderSelection(preferredProvider: selectedProviderID())
        print("Transcription: using \(selection.provider.displayName)")
        return selection.provider
    }

    static func makeProvider(preferredProviderID: String) -> any BuddyTranscriptionProvider {
        let selection = resolveProviderSelection(
            preferredProvider: BuddyTranscriptionProviderID(rawValue: preferredProviderID)
        )
        print("Transcription: using \(selection.provider.displayName)")
        return selection.provider
    }

    static func currentProviderSelection() -> ProviderSelection {
        resolveProviderSelection(preferredProvider: selectedProviderID())
    }

    static func providerSelection(preferredProviderID: String) -> ProviderSelection {
        resolveProviderSelection(
            preferredProvider: BuddyTranscriptionProviderID(rawValue: preferredProviderID)
        )
    }

    static func providerIDsForSelectionGrid() -> [BuddyTranscriptionProviderID] {
        // Built-in / cloud STT providers are disabled; only local mlx-audio is selectable.
        [.localMLXAudio]
    }

    static func selectedProviderID() -> BuddyTranscriptionProviderID {
        .localMLXAudio
    }

    private static func resolveProviderSelection(preferredProvider: BuddyTranscriptionProviderID? = nil) -> ProviderSelection {
        // Built-in / cloud STT providers (OpenAI Whisper, Apple Speech, FluidAudio/Parakeet,
        // Deepgram, AssemblyAI) remain compiled in the codebase but unreachable so no
        // OpenAI key prompt, Apple Speech authorization, or FluidAudio model load occurs.
        _ = preferredProvider
        return ProviderSelection(
            requestedProviderID: .localMLXAudio,
            displayedProviderID: .localMLXAudio,
            provider: LocalMLXAudioTranscriptionProvider()
        )
    }
}
