# Order: screen context for non-English speech + reply language

Working copy: /root/syncthing_data/hermes_data/openclicky (Swift, macOS app "OpenClicky").

Three defects, the user speaks German to the app: (a) the visual-context gate only knows English phrases, so a German screen question never captures a screenshot and the model is told "No screenshot is available"; (b) the answer model is fixed to Apple's on-device model, which cannot see images at all, so it says "I don't see the screen"; (c) replies come back in a different language than the one spoken.

Do exactly the three changes below. Do not reformat, reorder, rename or "clean up" anything else. Do not create new .swift files (a new file would not be in the Xcode target). English comments only. No changes to the state machine, logging, telemetry or call sites.

## 1. Multilingual screen-context gate

File: `cursor-buddy/CompanionManager+AIResponsePipeline.swift`, function `static func shouldAttachScreenContext(to transcript: String, recentConversationHistory: [(userPlaceholder: String, assistantResponse: String)] = []) -> Bool`.

Extend the existing two local collections in place, keeping their current order and the rest of the function untouched:

In `explicitVisualPhrases`, append these literals (all lowercase, they are matched against a lowercased transcript):
- German: "meinen bildschirm", "den bildschirm", "auf dem bildschirm", "dieser bildschirm", "diese seite", "dieses fenster", "diesem fenster", "dieses feld", "dieses menü", "diesen knopf", "was siehst du", "siehst du", "schau dir", "schau mal", "zeig mir wo", "wo finde ich", "wo ist der", "wo ist die", "wo ist das", "markiere", "umkreise", "rahmen um", "rechteck um", "pfeil auf"
- Russian: "на экране", "мой экран", "этот экран", "это окно", "это поле", "это меню", "эта кнопка", "где находится", "где найти", "покажи где", "что ты видишь", "ты видишь", "обведи", "выдели", "стрелку на"
- Ukrainian: "на екрані", "мій екран", "це вікно", "це поле", "це меню", "ця кнопка", "де знаходиться", "де знайти", "покажи де", "що ти бачиш", "ти бачиш", "обведи", "виділи"

In `visualTokens`, append: "bildschirm", "fenster", "menü", "schaltfläche", "seite", "экран", "окно", "меню", "кнопка", "страница", "екран", "вікно", "сторінка".

Nothing else in that function changes.

## 2. On-device text recognition instead of "cannot see images"

File: `cursor-buddy/AppleFoundationModelsVoiceClient.swift`.

The model there is text-only. Keep the signature of `analyzeVoiceResponse` exactly as it is and keep the existing flow (`SystemLanguageModel`, `LanguageModelSession`, history prefix, empty-response error). Replace only the block that currently appends the "cannot see images" note.

Add, in the same file:

```swift
import CoreGraphics
import ImageIO
import Vision
```

Implement:

- `private nonisolated static func recognizedScreenLines(fromJPEGData data: Data) -> [String]` — decode with `CGImageSourceCreateWithData`; build a downscaled image with `CGImageSourceCreateThumbnailAtIndex` and options `[kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2200, kCGImageSourceShouldCacheImmediately: true]` (fall back to the full image when the thumbnail fails). Run `VNRecognizeTextRequest` with `recognitionLevel = .accurate`, `usesLanguageCorrection = true`, `automaticallyDetectsLanguage = true`. For every observation that has at least one candidate, take `topCandidates(1).first!.string`. Position from the observation's `boundingBox`, converted to percent of the image measured from the TOP-LEFT corner: `leftPercent = boundingBox.minX * 100`, `topPercent = (1 - boundingBox.maxY) * 100`, both rounded to whole numbers. Return lines formatted exactly as: `"'<recognized text>' — left ~<n>%, top ~<m>%"`. Sort observations top-to-bottom (`boundingBox.maxY` descending), then left-to-right (`boundingBox.minX` ascending). Cap at 200 lines per image. Return `[]` when nothing is recognized.
- In `analyzeVoiceResponse`, when `images` is not empty, run the recognition for each image, off the main actor (`await Task.detached(priority: .userInitiated) { ... }.value`); the helper must be `nonisolated` so this compiles.
- Build a text block per image: a header line `screen "<label from images[i].label>":` followed by that image's lines, images separated by one blank line. Skip images with no lines but count them.

New instruction text (append to `instructions` only when `images` is not empty):

```
Note: this on-device model cannot see the attached screenshots. OpenClicky therefore ran on-device text recognition on them. The lines below are the text that is visible on the user's screen right now, with approximate positions in percent from the top-left corner of that screen. Use these lines as your view of the screen: answer screen questions from them, name what is visible, and describe where something is (left, right, top, bottom) from the percentages. Never say that you cannot see the screen. If the user asks how, say briefly that you read the screen through text recognition. If the request needs something text recognition does not cover (colors, layout, images, icons without text), say that plainly in one short sentence.

<the assembled block>
```

When `images` is not empty but nothing at all was recognized, use instead:

```
Note: this on-device model cannot see the attached screenshots and on-device text recognition found no readable text on the screen. Say briefly that the screen text could not be read.
```

`userPrompt` and the conversation-history prefix stay unchanged.

## 3. Reply language follows the current utterance

File: `cursor-buddy/CompanionManager.swift`.

In BOTH system prompts, `companionVoiceResponseSystemPrompt` and `companionRealtimeVoiceSystemPrompt`, add one bullet as the FIRST entry of the `response style:` list (same indentation as the neighbouring bullets):

```
- the language of the user's current utterance decides your reply language: german → german, russian → russian, ukrainian → ukrainian, english → english. earlier turns, memory or screen text may be in another language; the current utterance always wins, so never continue in the language of an earlier turn. never mention this rule.
```

Do not change any other prompt text.

## Report

End with:
1. the changed files, one sentence each;
2. the observable behaviour in two lines;
3. confirmation that no other file and no new file was touched.
