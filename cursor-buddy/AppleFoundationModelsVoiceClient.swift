//
//  AppleFoundationModelsVoiceClient.swift
//  cursor-buddy
//
//  On-device voice responses via Apple Foundation Models (Apple Intelligence).
//  Free local inference — no API key. Text-only; screenshots are described
//  as "not available to this model" rather than uploaded.
//

import CoreGraphics
import Foundation
import ImageIO
import Vision

#if canImport(FoundationModels)
import FoundationModels
#endif

@MainActor
enum AppleFoundationModelsVoiceClient {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    /// Generate a spoken-style reply. Emits a single full-text chunk when complete
    /// (FoundationModels does not expose the same SSE delta path as cloud models).
    static func analyzeVoiceResponse(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)] = [],
        userPrompt: String,
        onTextChunk: @MainActor @Sendable @escaping (String) -> Void
    ) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let model = SystemLanguageModel.default
            guard model.isAvailable else {
                throw NSError(
                    domain: "AppleFoundationModelsVoiceClient",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Apple Foundation Models are not available on this Mac."]
                )
            }

            var instructions = systemPrompt
            if !images.isEmpty {
                let recognitionResult: (blocks: [String], emptyImageCount: Int) = await Task.detached(priority: .userInitiated) {
                    var blocks: [String] = []
                    var emptyImageCount = 0
                    for image in images {
                        let recognizedLines = Self.recognizedScreenLines(fromJPEGData: image.data)
                        if recognizedLines.isEmpty {
                            emptyImageCount += 1
                            continue
                        }
                        let header = "screen \"\(image.label)\":"
                        blocks.append(([header] + recognizedLines).joined(separator: "\n"))
                    }
                    return (blocks, emptyImageCount)
                }.value

                if recognitionResult.blocks.isEmpty || recognitionResult.emptyImageCount == images.count {
                    instructions += """


                    Note: this on-device model cannot see the attached screenshots and on-device text recognition found no readable text on the screen. Say briefly that the screen text could not be read.
                    """
                } else {
                    let assembledBlock = recognitionResult.blocks.joined(separator: "\n\n")
                    instructions += """


                    Note: this on-device model cannot see the attached screenshots. OpenClicky therefore ran on-device text recognition on them. The lines below are the text that is visible on the user's screen right now, with approximate positions in percent from the top-left corner of that screen. Use these lines as your view of the screen: answer screen questions from them, name what is visible, and describe where something is (left, right, top, bottom) from the percentages. Never say that you cannot see the screen. If the user asks how, say briefly that you read the screen through text recognition. If the request needs something text recognition does not cover (colors, layout, images, icons without text), say that plainly in one short sentence.

                    To point at a recognized line, convert its position into the image pixel size that is named in the screen header: x = left% divided by 100 times the image width, y = top% divided by 100 times the image height, and emit [POINT:x,y:short label]. Never invent coordinates for something that is not in the lines below.

                    \(assembledBlock)
                    """
                }
            }

            let session = LanguageModelSession(instructions: instructions)

            var prompt = ""
            for turn in conversationHistory.suffix(6) {
                prompt += "User: \(turn.userPlaceholder)\nAssistant: \(turn.assistantResponse)\n\n"
            }
            prompt += userPrompt

            let response = try await session.respond(to: prompt)
            let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                throw NSError(
                    domain: "AppleFoundationModelsVoiceClient",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Apple on-device model returned an empty response."]
                )
            }
            onTextChunk(text)
            return text
        }
        #endif

        throw NSError(
            domain: "AppleFoundationModelsVoiceClient",
            code: -3,
            userInfo: [NSLocalizedDescriptionKey: "Apple Foundation Models require macOS 26 with Apple Intelligence."]
        )
    }

    private nonisolated static func recognizedScreenLines(fromJPEGData data: Data) -> [String] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return []
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 2200,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return []
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results, !observations.isEmpty else {
            return []
        }

        let sorted = observations.sorted { lhs, rhs in
            if lhs.boundingBox.maxY != rhs.boundingBox.maxY {
                return lhs.boundingBox.maxY > rhs.boundingBox.maxY
            }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }

        // Apple's on-device model has a small context window (~4k tokens),
        // so keep the recognized text short: fewer lines, shorter strings.
        let maxLines = 80
        let maxLineLength = 120

        var lines: [String] = []
        lines.reserveCapacity(min(sorted.count, maxLines))
        for observation in sorted {
            guard let candidate = observation.topCandidates(1).first else {
                continue
            }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                continue
            }
            let clippedText = text.count > maxLineLength
                ? String(text.prefix(maxLineLength)) + "…"
                : text
            let leftPercent = Int((observation.boundingBox.minX * 100).rounded())
            let topPercent = Int(((1 - observation.boundingBox.maxY) * 100).rounded())
            lines.append("'\(clippedText)' — left ~\(leftPercent)%, top ~\(topPercent)%")
            if lines.count >= maxLines {
                break
            }
        }
        return lines
    }
}
