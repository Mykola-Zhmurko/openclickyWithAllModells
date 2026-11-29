The project does not compile. Fix this one compiler error, nothing else:

`cursor-buddy/OpenClickyWakeWordManager.swift:130:87` — `Value of optional type 'AVAudioEngine?' must be unwrapped to refer to member 'isRunning' of wrapped base type 'AVAudioEngine'`

The line is:
`let hadActiveSession = isListening || isStarting || recognitionTask != nil || audioEngine.isRunning`
where `audioEngine` is declared `private var audioEngine: AVAudioEngine?`.

Fix it in the smallest correct way (optional chaining with a sensible default), keep the existing meaning of `hadActiveSession` (a running engine counts as an active session; no engine counts as not running), and keep the surrounding code untouched.

After the change:
1. Search the whole `cursor-buddy` target for other direct member accesses on the optional `audioEngine` that could fail the same way and report them (fix only if they are genuinely broken, e.g. `.isRunning`, `.inputNode` without `?`).
2. List the edited file(s) with one sentence each.
