# AUFTRAG: Dropdowns für lokale Audio-Modell-IDs und TTS-Stimme

Projekt: `cursor-buddy/` (OpenClicky, SwiftUI macOS). Alle Texte im Code und in der UI auf **Englisch**, keine Emojis, kein `xcodebuild`.

## Ziel

In dem Settings-Bereich `localMLXAudioSettingsGroup` (`cursor-buddy/OpenClickySettingsWindowManager.swift`, ca. Zeile 812–916) sind drei Felder heute reine Textfelder:

1. `TTS model ID` (Zeile ~828)
2. `TTS voice (optional)` (Zeile ~842)
3. `STT model ID` (Zeile ~879)

Alle drei sollen **aus einer Dropdown-Liste auswählbar** sein. Freie Eingabe einer eigenen ID muss weiter möglich bleiben.

## 1. Neue Datei: `cursor-buddy/LocalMLXAudioCatalog.swift`

Neue, kleine Datei (das Xcode-Projekt nutzt `PBXFileSystemSynchronizedRootGroup`, neue Dateien im Ordner werden automatisch erkannt — `project.pbxproj` NICHT anfassen).

`nonisolated enum LocalMLXAudioCatalog` mit:

- `static func residentModelIDs() async -> [String]`
  `GET {base}/v1/models` mit `URLSession`, Timeout 5 s. Basis-URL über den vorhandenen `LocalMLXAudioEndpoint.normalizedBaseURL(...)` und `LocalMLXAudioEndpoint.modelsURL(baseURL:)` bilden (beide existieren in `LocalMLXAudioTTSClient.swift`). JSON `data[].id` dekodieren, leer/unbekannt → leere Liste, kein Throw.
- `static func onDiskModelIDs() -> [String]`
  Hugging-Face-Cache lesen: `HF_HOME` + `/hub`, `HUGGINGFACE_HUB_CACHE`, `~/Library/Caches/huggingface/hub`, `~/.cache/huggingface/hub`. Ordner `models--<org>--<name>` → `"<org>/<name>"`. Nur vorhandene Pfade prüfen, Fehler ignorieren.
- `static func modelIDs() async -> (ids: [String], serverReachable: Bool)`
  Resident + Disk zusammenführen, deduplizieren, alphabetisch sortieren. `serverReachable` = ob `/v1/models` geantwortet hat.
- `static func supportsTTS(_ id: String) -> Bool` / `static func supportsSTT(_ id: String) -> Bool`
  Klassifizierung über Schlüsselwörter auf `id.lowercased()`:
  - TTS: `tts`, `kokoro`, `dia`, `chatterbox`, `csm`, `soprano`, `orpheus`
  - STT: `whisper`, `parakeet`, `asr`, `voxtral`, `wav2vec`, `sensevoice`
  - Nicht klassifizierbare IDs gelten für **beide** (nichts ausblenden).
- `static func voiceIDs(forModel modelID: String) async -> [String]`
  `GET {base}/v1/audio/voices?model=<url-encoded id>`, Timeout 5 s, JSON `data[].id` (Fallback `name`).
  Ist die Antwort leer/404 und die Modell-ID enthält `qwen3-tts` + `customvoice`, dann die dokumentierte Sprecherliste zurückgeben:
  `Vivian, Serena, Uncle_Fu, Dylan, Eric, Ryan, Aiden`.
  Sonst leer.

Alle Netzwerkzugriffe nur aus der UI heraus aufrufen, nie beim App-Start.

## 2. Dropdowns in `OpenClickySettingsWindowManager.swift`

Neue View-Helfer (analog zu `textFieldRow`, gleiches Layout über `editableFieldRow`, gleiche Fonts):

- `dropdownRow(title:subtitle:systemImageName:selection:options:emptyOptionTitle:customPrompt:onSelect:)`
  - `Picker` mit `.pickerStyle(.menu)`, Einträge = `options` (dedupliziert, sortiert).
  - Der aktuell gespeicherte Wert wird **immer** als Eintrag ergänzt, wenn er nicht in der Liste steht.
  - Zusätzlich Eintrag `"Custom model ID…"` bzw. `"Custom voice…"` → setzt ein `@State`-Flag, das für diese Zeile das Dropdown durch ein `TextField` (bisheriges Verhalten) ersetzt, plus kleinen Button `"Show list"` zum Zurückwechseln. Speichern wie bisher über `companionManager.setLocalAudioTTSModelID(...)` / `setLocalAudioTTSVoice(...)` / `setLocalAudioSTTModelID(...)`.
- Stimme: erster Eintrag `"Model default (no voice)"` mit leerem Wert, damit man die Stimme wieder leeren kann.

Drei Zeilen ersetzen:

- **TTS model ID** → Optionen: alle Modell-IDs mit `supportsTTS == true`, aktueller Wert, Custom-Eintrag.
- **STT model ID** → Optionen: alle Modell-IDs mit `supportsSTT == true`, aktueller Wert, Custom-Eintrag.
- **TTS voice** → Optionen: `voiceIDs(forModel: localAudioTTSModelID)`, aktueller Wert, `Model default`, Custom-Eintrag.

## 3. Laden und Aktualisieren

- `@State` im Settings-View: `localAudioModelIDs: [String]`, `localAudioVoiceIDs: [String]`, `localAudioCatalogServerReachable: Bool`, `isLoadingLocalAudioCatalog: Bool` plus die Custom-Flags.
- `private func refreshLocalAudioCatalog() async`: Modelle laden (und Stimmen für das aktuelle TTS-Modell).
- Auslöser: `onAppear` des Gruppen-Containers, Änderung von `localAudioBaseURL`, Änderung von `localAudioTTSModelID` (dann Stimmen neu laden) und `NSApplication.didBecomeActiveNotification` (Fenster wird aktiv). Kein Polling.
- Ist der Server nicht erreichbar (`serverReachable == false`) und die Liste leer: statt Fehler nur ein kleiner Hinweis unter der Zeile, z. B. `"Server not reachable — showing downloaded models only."` bzw. Liste bleibt nutzbar, wenn Disk-Modelle vorhanden sind.

## 4. Regeln

- Nur diese zwei Dateien ändern (`OpenClickySettingsWindowManager.swift`, neu `LocalMLXAudioCatalog.swift`). Keine anderen Dateien, Tests oder `project.pbxproj`.
- Bestehende `@AppStorage`-Bindings, `companionManager.set...`-Aufrufe und die `Test TTS`/`Test STT`-Zeilen unverändert lassen.
- Code so einfach und lesbar wie möglich: klare Namen, kurze Funktionen, keine neuen Abhängigkeiten.
- Englische UI-Texte, keine Emojis.
- Kein `xcodebuild` ausführen.
