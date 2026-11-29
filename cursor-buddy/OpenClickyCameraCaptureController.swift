//
//  OpenClickyCameraCaptureController.swift
//  cursor-buddy
//
//  Camera device discovery, selection, preview, and still-frame capture for
//  OpenClicky's visual intelligence and meeting-notes workspaces.
//

import AppKit
@preconcurrency import AVFoundation
import Combine
import CoreImage
import Foundation

struct OpenClickyCameraDevice: Identifiable, Hashable {
    let id: String
    let localizedName: String
    let manufacturer: String?
    let modelID: String?

    var displayName: String {
        let trimmedManufacturer = manufacturer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedManufacturer.isEmpty,
              !localizedName.localizedCaseInsensitiveContains(trimmedManufacturer) else {
            return localizedName
        }
        return "\(localizedName) — \(trimmedManufacturer)"
    }
}

struct OpenClickyCameraFrame: Sendable {
    let data: Data
    let label: String
    let capturedAt: Date
    let width: Int
    let height: Int
}

final class OpenClickyCameraCaptureController: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = OpenClickyCameraCaptureController()

    @Published private(set) var availableCameras: [OpenClickyCameraDevice] = []
    @Published var selectedCameraID: String {
        didSet {
            guard oldValue != selectedCameraID else { return }
            UserDefaults.standard.set(selectedCameraID, forKey: AppBundleConfiguration.userCameraDeviceIDDefaultsKey)
            if isRunning {
                restartCaptureSession()
            }
        }
    }
    @Published private(set) var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @Published private(set) var isRunning = false
    @Published private(set) var latestPreviewImage: NSImage?
    @Published private(set) var latestFrameCapturedAt: Date?
    @Published private(set) var lastErrorMessage: String?

    private var captureSession: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private let captureQueue = DispatchQueue(label: "com.openclicky.camera.capture", qos: .userInitiated)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var latestFrame: OpenClickyCameraFrame?
    private var lastPreviewPublishAt: Date = .distantPast
    private var isConfigured = false

    private override init() {
        self.selectedCameraID = UserDefaults.standard.string(forKey: AppBundleConfiguration.userCameraDeviceIDDefaultsKey) ?? ""
        super.init()
    }

    var isAuthorized: Bool { authorizationStatus == .authorized }

    var selectedCameraName: String {
        selectedCameraDevice()?.localizedName ?? availableCameras.first?.localizedName ?? "Camera"
    }

    static func authorizationStatusDescription(
        _ status: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    ) -> String {
        switch status {
        case .notDetermined: return "not_determined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        @unknown default: return "unknown"
        }
    }

    static func permissionErrorMessage(for status: AVAuthorizationStatus) -> String {
        switch status {
        case .denied, .restricted:
            return "Camera permission is blocked in macOS Privacy settings."
        case .notDetermined:
            return "Camera permission was not granted."
        case .authorized:
            return "Camera permission is granted."
        @unknown default:
            return "Camera permission is unavailable."
        }
    }

    func refreshAvailableCameras(reportUnauthorized: Bool = false) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard status == .authorized else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.authorizationStatus = status
                self.availableCameras = []
                if reportUnauthorized {
                    self.lastErrorMessage = status == .notDetermined
                        ? "Camera permission is required to list cameras."
                        : Self.permissionErrorMessage(for: status)
                }
            }
            return
        }

        let devices = Self.discoverVideoDevices()
        let mapped = devices.map {
            OpenClickyCameraDevice(
                id: $0.uniqueID,
                localizedName: $0.localizedName,
                manufacturer: $0.manufacturer,
                modelID: $0.modelID
            )
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.availableCameras = mapped
            if self.selectedCameraID.isEmpty || !mapped.contains(where: { $0.id == self.selectedCameraID }) {
                self.selectedCameraID = mapped.first?.id ?? ""
            }
            self.authorizationStatus = status
            if reportUnauthorized {
                self.lastErrorMessage = nil
            }
        }
    }

    func requestCameraAccessIfNeeded() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        await MainActor.run {
            authorizationStatus = status
        }
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    continuation.resume(returning: granted)
                }
            }
            let updatedStatus = AVCaptureDevice.authorizationStatus(for: .video)
            await MainActor.run {
                authorizationStatus = updatedStatus
                if !granted {
                    lastErrorMessage = "Camera permission was not granted."
                } else {
                    lastErrorMessage = nil
                }
            }
            if !granted {
                OpenClickyMessageLogStore.shared.append(
                    lane: "visual",
                    direction: "error",
                    event: "camera.permission_denied",
                    fields: [
                        "authorizationStatus": Self.authorizationStatusDescription(updatedStatus),
                        "error": "Camera permission was not granted."
                    ]
                )
            }
            return granted
        case .denied, .restricted:
            let message = Self.permissionErrorMessage(for: status)
            await MainActor.run {
                lastErrorMessage = message
            }
            OpenClickyMessageLogStore.shared.append(
                lane: "visual",
                direction: "error",
                event: "camera.permission_denied",
                fields: [
                    "authorizationStatus": Self.authorizationStatusDescription(status),
                    "error": message
                ]
            )
            return false
        @unknown default:
            let message = Self.permissionErrorMessage(for: status)
            await MainActor.run {
                lastErrorMessage = message
            }
            OpenClickyMessageLogStore.shared.append(
                lane: "visual",
                direction: "error",
                event: "camera.permission_denied",
                fields: [
                    "authorizationStatus": Self.authorizationStatusDescription(status),
                    "error": message
                ]
            )
            return false
        }
    }

    func startCaptureSession() {
        Task {
            guard await requestCameraAccessIfNeeded() else { return }
            refreshAvailableCameras()
            captureQueue.async { [weak self = self] in
                self?.configureAndStartOnCaptureQueue()
            }
        }
    }

    func stopCaptureSession() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            if let session = self.captureSession, session.isRunning {
                session.stopRunning()
            }
            DispatchQueue.main.async {
                self.isRunning = false
            }
        }
    }

    func restartCaptureSession() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            if let session = self.captureSession, session.isRunning {
                session.stopRunning()
            }
            self.isConfigured = false
            self.configureAndStartOnCaptureQueue()
        }
    }

    func captureJPEGFrame(labelPrefix: String = "camera") async throws -> OpenClickyCameraFrame {
        if !isRunning {
            try await ensureCaptureSessionRunning()
        } else if AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
            stopCaptureSession()
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            let message = Self.permissionErrorMessage(for: status)
            await MainActor.run {
                authorizationStatus = status
                lastErrorMessage = message
            }
            throw NSError(
                domain: "OpenClickyCameraCaptureController",
                code: -5,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if let frame = captureQueue.sync(execute: { latestFrame }) {
                let label = "\(labelPrefix): \(selectedCameraName) (image dimensions: \(frame.width)x\(frame.height) pixels)"
                return OpenClickyCameraFrame(
                    data: frame.data,
                    label: label,
                    capturedAt: frame.capturedAt,
                    width: frame.width,
                    height: frame.height
                )
            }
            try await Task.sleep(nanoseconds: 80_000_000)
        }

        throw NSError(
            domain: "OpenClickyCameraCaptureController",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: "No camera frame was available yet."]
        )
    }

    private func ensureCaptureSessionRunning() async throws {
        guard await requestCameraAccessIfNeeded() else {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            throw NSError(
                domain: "OpenClickyCameraCaptureController",
                code: -5,
                userInfo: [NSLocalizedDescriptionKey: Self.permissionErrorMessage(for: status)]
            )
        }

        refreshAvailableCameras()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            captureQueue.async { [weak self = self] in
                guard let self else {
                    continuation.resume(returning: ())
                    return
                }
                if let error = self.configureAndStartOnCaptureQueue() {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    @discardableResult
    private func configureAndStartOnCaptureQueue() -> Error? {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard status == .authorized else {
            let message = Self.permissionErrorMessage(for: status)
            DispatchQueue.main.async { [weak self] in
                self?.authorizationStatus = status
                self?.lastErrorMessage = message
            }
            return NSError(
                domain: "OpenClickyCameraCaptureController",
                code: -5,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }

        do {
            if !isConfigured {
                try configureSessionOnCaptureQueue()
            }
            if let session = captureSession, !session.isRunning {
                session.startRunning()
            }
            DispatchQueue.main.async { [weak self] in
                self?.isRunning = true
                self?.lastErrorMessage = nil
                self?.authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
            }
            return nil
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.isRunning = false
                self?.lastErrorMessage = error.localizedDescription
            }
            return error
        }
    }

    private func configureSessionOnCaptureQueue() throws {
        let session = captureSession ?? AVCaptureSession()
        captureSession = session
        let output = videoOutput ?? AVCaptureVideoDataOutput()
        videoOutput = output

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }

        session.sessionPreset = .high

        guard let device = selectedAVCaptureDevice() else {
            throw NSError(
                domain: "OpenClickyCameraCaptureController",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No camera is connected."]
            )
        }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw NSError(
                domain: "OpenClickyCameraCaptureController",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "OpenClicky could not attach the selected camera."]
            )
        }
        session.addInput(input)

        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        output.setSampleBufferDelegate(self, queue: captureQueue)
        guard session.canAddOutput(output) else {
            throw NSError(
                domain: "OpenClickyCameraCaptureController",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "OpenClicky could not attach camera frame output."]
            )
        }
        session.addOutput(output)

        if let connection = output.connection(with: .video) {
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = device.position == .front || device.position == .unspecified
            }
            if #available(macOS 14.0, *) {
                let landscapeRotationAngle: CGFloat = 0
                if connection.isVideoRotationAngleSupported(landscapeRotationAngle) {
                    connection.videoRotationAngle = landscapeRotationAngle
                }
            } else if connection.isVideoOrientationSupported {
                connection.videoOrientation = .landscapeRight
            }
        }

        DispatchQueue.main.async { [weak self] in
            self?.selectedCameraID = device.uniqueID
        }
        isConfigured = true
    }

    private func selectedCameraDevice() -> OpenClickyCameraDevice? {
        availableCameras.first { $0.id == selectedCameraID }
    }

    private func selectedAVCaptureDevice() -> AVCaptureDevice? {
        let devices = Self.discoverVideoDevices()
        if let selected = devices.first(where: { $0.uniqueID == selectedCameraID }) {
            return selected
        }
        return devices.first
    }

    private static func discoverVideoDevices() -> [AVCaptureDevice] {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            return []
        }
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        return discoverySession.devices.sorted { lhs, rhs in
            lhs.localizedName.localizedCaseInsensitiveCompare(rhs.localizedName) == .orderedAscending
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        guard let jpegData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) else { return }

        let now = Date()
        let frame = OpenClickyCameraFrame(
            data: jpegData,
            label: "camera",
            capturedAt: now,
            width: cgImage.width,
            height: cgImage.height
        )
        latestFrame = frame

        guard now.timeIntervalSince(lastPreviewPublishAt) >= 0.16 else { return }
        lastPreviewPublishAt = now
        let previewImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        DispatchQueue.main.async { [weak self] in
            self?.latestPreviewImage = previewImage
            self?.latestFrameCapturedAt = now
        }
    }
}
