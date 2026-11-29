Change camera handling in this macOS app (project `cursor-buddy`, product OpenClicky) so that macOS never asks for camera permission unless the user actually requests a camera image.

Observed problem: pressing the global push-to-talk shortcut (Control+Option) triggers both the microphone and the camera permission prompt, although no camera image is needed. Cause: `OpenClickyCameraCaptureController.shared` is initialised (and `refreshAvailableCameras()` runs, which uses `AVCaptureDevice.DiscoverySession`) during normal voice flow, and touching the device list is what makes macOS show the camera prompt.

Requirements:
1. Nothing in the normal start-up, voice, screen-capture, settings-only or permission-refresh paths may touch `AVCaptureDevice` discovery, an `AVCaptureSession`, or `OpenClickyCameraCaptureController.shared` before the user asks for a camera image. Make the controller initialise lazily: only when a camera frame is actually requested, or when the camera settings page/window is opened by the user.
2. Find every call site (for example `captureCameraFrameForVoiceResponseIfAvailable`, the visual-intelligence pipeline, settings/permissions surfaces, `CompanionManager` init, any `refreshAllPermissions()` path) and make them not instantiate the camera controller. Where a permission state is displayed, read it via `AVCaptureDevice.authorizationStatus(for: .video)`, which does not prompt.
3. Keep behaviour when a camera is actually requested: check `authorizationStatus`, request access only then, and if denied report it in the existing error/telemetry style instead of failing silently.
4. Do not change microphone, screen recording or accessibility handling.
5. Simple, readable change; no new dependencies.

After the change, list every edited file with one sentence, and name the call sites you changed so the fix can be verified (expected: pressing Control+Option asks for the microphone only, not the camera).
