import Foundation
import SwiftUI
import Combine
import AVFoundation
import Vision
import PhotosUI
import UIKit
import CoreGraphics
import ImageIO

nonisolated enum NativeScannerMode: String, Sendable {
    case barcode
    case ocr
}

/// Dedicated background camera + Vision engine so AVCaptureSession never blocks the main thread.
nonisolated final class ScannerCameraEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.form.scanner.session", qos: .userInitiated)
    private let visionQueue = DispatchQueue(label: "com.form.scanner.vision", qos: .userInitiated)
    private let stateLock = NSLock()

    private var videoDevice: AVCaptureDevice?
    private var videoOutput = AVCaptureVideoDataOutput()
    private var photoOutput = AVCapturePhotoOutput()
    private var isConfigured = false

    private var _barcodeEnabled = true
    private var _isProcessingVideoFrame = false
    private var _lastVisionTimestamp: CFAbsoluteTime = 0
    private var _lastEmittedCode: String?
    private var _lastEmittedTime: CFAbsoluteTime = 0
    private var _latestPixelBuffer: CVPixelBuffer?

    private var photoCompletion: (@Sendable (CGImage?, CGImagePropertyOrientation) -> Void)?

    var onBarcodeCandidate: ((String) -> Void)?
    var onTorchAvailabilityChanged: ((Bool) -> Void)?

    func setBarcodeScanningEnabled(_ enabled: Bool) {
        stateLock.lock()
        _barcodeEnabled = enabled
        stateLock.unlock()
    }

    func resetBarcodeCooldown() {
        stateLock.lock()
        _lastEmittedCode = nil
        _lastEmittedTime = 0
        stateLock.unlock()
    }

    func start() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.configureIfNeeded()
            if self.isConfigured && !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if let dev = self.videoDevice, dev.hasTorch, dev.torchMode != .off {
                try? dev.lockForConfiguration()
                dev.torchMode = .off
                dev.unlockForConfiguration()
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func setTorch(_ on: Bool) {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.videoDevice, dev.hasTorch else { return }
            do {
                try dev.lockForConfiguration()
                if on && dev.isTorchModeSupported(.on) {
                    try dev.setTorchModeOn(level: 0.85)
                } else {
                    dev.torchMode = .off
                }
                dev.unlockForConfiguration()
            } catch {
                // Ignore transient torch errors
            }
        }
    }

    func focus(atDevicePoint point: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self = self, let dev = self.videoDevice else { return }
            do {
                try dev.lockForConfiguration()
                if dev.isFocusPointOfInterestSupported {
                    dev.focusPointOfInterest = point
                    if dev.isFocusModeSupported(.continuousAutoFocus) {
                        dev.focusMode = .continuousAutoFocus
                    } else if dev.isFocusModeSupported(.autoFocus) {
                        dev.focusMode = .autoFocus
                    }
                }
                if dev.isExposurePointOfInterestSupported {
                    dev.exposurePointOfInterest = point
                    if dev.isExposureModeSupported(.continuousAutoExposure) {
                        dev.exposureMode = .continuousAutoExposure
                    }
                }
                dev.unlockForConfiguration()
            } catch {
                // Ignore focus lock errors
            }
        }
    }

    func captureStillPhoto(completion: @escaping @Sendable (CGImage?, CGImagePropertyOrientation) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(nil, .right) }
                return
            }
            if self.session.isRunning, self.session.outputs.contains(self.photoOutput) {
                self.stateLock.lock()
                self.photoCompletion = completion
                self.stateLock.unlock()

                let settings = AVCapturePhotoSettings()
                settings.flashMode = .off
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            } else {
                self.fallbackFromLatestBuffer(completion: completion)
            }
        }
    }

    func recognizeLabel(cgImage: CGImage, orientation: CGImagePropertyOrientation, completion: @escaping @Sendable (ParsedNutritionLabel?) -> Void) {
        visionQueue.async {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["ru-RU", "en-US"]
            request.usesLanguageCorrection = true
            request.minimumTextHeight = 0.012

            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
            do {
                try handler.perform([request])
                let obs = request.results ?? []
                let parsed = NutritionLabelParser.parse(observations: obs)
                DispatchQueue.main.async {
                    completion(parsed)
                }
            } catch {
                DispatchQueue.main.async {
                    completion(nil)
                }
            }
        }
    }

    // MARK: - Session Configuration

    private func configureIfNeeded() {
        if isConfigured { return }
        session.beginConfiguration()
        session.sessionPreset = .photo

        defer {
            session.commitConfiguration()
        }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInWideAngleCamera],
            mediaType: .video,
            position: .back
        )
        guard let device = discovery.devices.first ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            return
        }

        session.addInput(input)
        self.videoDevice = device

        try? device.lockForConfiguration()
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isAutoFocusRangeRestrictionSupported {
            device.autoFocusRangeRestriction = .near
        }
        device.unlockForConfiguration()

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.setSampleBufferDelegate(self, queue: visionQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        }

        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
        }

        isConfigured = true
        let hasTorch = device.hasTorch
        DispatchQueue.main.async { [weak self] in
            self?.onTorchAvailabilityChanged?(hasTorch)
        }
    }

    private func fallbackFromLatestBuffer(completion: @escaping @Sendable (CGImage?, CGImagePropertyOrientation) -> Void) {
        stateLock.lock()
        let pb = _latestPixelBuffer
        stateLock.unlock()

        guard let pixelBuffer = pb else {
            DispatchQueue.main.async { completion(nil, .right) }
            return
        }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let ciContext = CIContext()
        let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent)
        DispatchQueue.main.async {
            completion(cgImage, .right)
        }
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        stateLock.lock()
        _latestPixelBuffer = pixelBuffer
        let barcodeEnabled = _barcodeEnabled
        let busy = _isProcessingVideoFrame
        let now = CFAbsoluteTimeGetCurrent()
        let tooSoon = (now - _lastVisionTimestamp) < 0.085 // ~12 fps max
        if !barcodeEnabled || busy || tooSoon {
            stateLock.unlock()
            return
        }
        _isProcessingVideoFrame = true
        _lastVisionTimestamp = now
        stateLock.unlock()

        defer {
            stateLock.lock()
            _isProcessingVideoFrame = false
            stateLock.unlock()
        }

        let request = VNDetectBarcodesRequest()
        request.symbologies = [.ean13, .ean8, .upce, .code128]
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right, options: [:])
        do {
            try handler.perform([request])
            guard let results = request.results, !results.isEmpty else { return }
            for obs in results {
                guard let raw = obs.payloadStringValue else { continue }
                let digits = raw.filter { $0.isNumber }
                guard Self.isValidBarcode(digits, symbology: obs.symbology) else { continue }

                stateLock.lock()
                let sameRecent = (self._lastEmittedCode == digits) && ((CFAbsoluteTimeGetCurrent() - self._lastEmittedTime) < 2.2)
                if !sameRecent {
                    self._lastEmittedCode = digits
                    self._lastEmittedTime = CFAbsoluteTimeGetCurrent()
                }
                stateLock.unlock()

                if !sameRecent {
                    DispatchQueue.main.async { [weak self] in
                        self?.onBarcodeCandidate?(digits)
                    }
                }
                break
            }
        } catch {
            // Ignore per-frame Vision detection errors
        }
    }

    // MARK: - AVCapturePhotoCaptureDelegate

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        stateLock.lock()
        let completion = photoCompletion
        photoCompletion = nil
        stateLock.unlock()

        guard let completion = completion else { return }
        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let uiImage = UIImage(data: data),
              let cgImage = uiImage.cgImage else {
            fallbackFromLatestBuffer(completion: completion)
            return
        }

        let orient = Self.cgOrientation(from: uiImage.imageOrientation)
        DispatchQueue.main.async {
            completion(cgImage, orient)
        }
    }

    // MARK: - Barcode & Image Helpers

    private static func isValidBarcode(_ digits: String, symbology: VNBarcodeSymbology) -> Bool {
        if symbology == .ean13 {
            guard digits.count == 13 else { return false }
            return validEANChecksum(digits)
        }
        if symbology == .ean8 {
            guard digits.count == 8 else { return false }
            return validEANChecksum(digits)
        }
        if symbology == .upce {
            return digits.count == 8 && (digits.first == "0" || digits.first == "1")
        }
        return digits.count >= 8 && digits.count <= 14
    }

    private static func validEANChecksum(_ digits: String) -> Bool {
        let nums = digits.compactMap { Int(String($0)) }
        guard nums.count == digits.count, nums.count >= 8 else { return false }
        let bodyLen = nums.count - 1
        var sum = 0
        for i in 0..<bodyLen {
            let weight = ((bodyLen - i) % 2 == 1) ? 3 : 1
            sum += nums[i] * weight
        }
        let check = (10 - (sum % 10)) % 10
        return check == nums[bodyLen]
    }

    static func cgOrientation(from uiOrientation: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch uiOrientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .right
        }
    }
}

// MARK: - ViewModel

@MainActor
final class NativeScannerViewModel: ObservableObject {
    @Published var mode: NativeScannerMode
    @Published var linkedBarcode: String?
    @Published var isTorchOn = false
    @Published var hasTorch = false
    @Published var cameraStatus: AVAuthorizationStatus = .notDetermined
    @Published var isLookingUpBarcode = false
    @Published var isProcessingOCR = false
    @Published var isReticleHighlighted = false
    @Published var notFoundBarcode: String?
    @Published var notFoundSuggestedName: String?
    @Published var notFoundPackWeightG: Double?
    @Published var ocrErrorMessage: String?
    @Published var focusTapPoint: CGPoint?
    @Published var detectedBarcodeLabel: String?

    let engine = ScannerCameraEngine()
    private let onComplete: ([String: Any]) -> Void
    private var isDismissed = false
    private var linkedSuggestedName: String?
    private var linkedPackWeightG: Double?
    private var cancellables = Set<AnyCancellable>()

    init(
        initialMode: NativeScannerMode,
        initialBarcode: String?,
        onComplete: @escaping ([String: Any]) -> Void
    ) {
        self.mode = initialMode
        self.linkedBarcode = initialBarcode
        self.onComplete = onComplete

        engine.setBarcodeScanningEnabled(initialMode == .barcode)

        engine.onTorchAvailabilityChanged = { [weak self] available in
            self?.hasTorch = available
        }
        engine.onBarcodeCandidate = { [weak self] code in
            self?.handleDetectedBarcode(code)
        }

        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                self?.engine.stop()
                self?.isTorchOn = false
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self = self, !self.isDismissed, self.cameraStatus == .authorized else { return }
                self.engine.start()
            }
            .store(in: &cancellables)
    }

    func onAppear() {
        checkCameraAuthorization()
    }

    func shutdown() {
        isDismissed = true
        engine.stop()
        isTorchOn = false
    }

    func switchMode(_ newMode: NativeScannerMode) {
        guard mode != newMode else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        mode = newMode
        ocrErrorMessage = nil
        notFoundBarcode = nil
        notFoundSuggestedName = nil
        notFoundPackWeightG = nil
        detectedBarcodeLabel = nil
        isReticleHighlighted = false
        engine.resetBarcodeCooldown()
        engine.setBarcodeScanningEnabled(newMode == .barcode)
    }

    func toggleTorch() {
        guard hasTorch else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        isTorchOn.toggle()
        engine.setTorch(isTorchOn)
    }

    func tapToFocus(viewPoint: CGPoint, devicePoint: CGPoint) {
        focusTapPoint = viewPoint
        engine.focus(atDevicePoint: devicePoint)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self] in
            if self?.focusTapPoint == viewPoint {
                self?.focusTapPoint = nil
            }
        }
    }

    func captureAndRecognizeLabel() {
        guard !isProcessingOCR else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        isProcessingOCR = true
        ocrErrorMessage = nil

        engine.captureStillPhoto { [weak self] cgImage, orientation in
            DispatchQueue.main.async {
                guard let self = self, !self.isDismissed else { return }
                guard let cgImage = cgImage else {
                    self.isProcessingOCR = false
                    self.ocrErrorMessage = "Не удалось получить снимок с камеры. Попробуйте ещё раз."
                    return
                }
                self.runVisionOCR(cgImage: cgImage, orientation: orientation)
            }
        }
    }

    func processGalleryImageData(_ data: Data) {
        guard !isProcessingOCR else { return }
        guard let uiImage = UIImage(data: data), let cgImage = uiImage.cgImage else {
            ocrErrorMessage = "Не удалось открыть выбранное фото."
            return
        }
        isProcessingOCR = true
        ocrErrorMessage = nil
        if mode != .ocr {
            switchMode(.ocr)
        }
        let orientation = ScannerCameraEngine.cgOrientation(from: uiImage.imageOrientation)
        runVisionOCR(cgImage: cgImage, orientation: orientation)
    }

    func switchToOcrWithNotFoundBarcode() {
        guard let code = notFoundBarcode else { return }
        linkedBarcode = code
        linkedSuggestedName = notFoundSuggestedName
        linkedPackWeightG = notFoundPackWeightG
        notFoundBarcode = nil
        notFoundSuggestedName = nil
        notFoundPackWeightG = nil
        switchMode(.ocr)
    }

    func resumeBarcodeScanning() {
        notFoundBarcode = nil
        notFoundSuggestedName = nil
        notFoundPackWeightG = nil
        detectedBarcodeLabel = nil
        isReticleHighlighted = false
        engine.resetBarcodeCooldown()
        engine.setBarcodeScanningEnabled(mode == .barcode)
    }

    func enterNotFoundBarcodeManually() {
        guard let code = notFoundBarcode else { return }
        var payload: [String: Any] = [
            "type": "manual_barcode",
            "barcode": code
        ]
        if let name = notFoundSuggestedName, !name.isEmpty {
            payload["suggestedName"] = name
        }
        if let pw = notFoundPackWeightG, pw > 0 {
            payload["packWeightG"] = pw
        }
        finishWithPayload(payload)
    }

    func openFallbackAIPlate() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        finishWithPayload(["type": "fallback_ai_plate"])
    }

    // MARK: - Private Flows

    private func checkCameraAuthorization() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        cameraStatus = status
        if status == .authorized {
            engine.start()
        } else if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self, !self.isDismissed else { return }
                    self.cameraStatus = granted ? .authorized : .denied
                    if granted {
                        self.engine.start()
                    }
                }
            }
        }
    }

    private func handleDetectedBarcode(_ code: String) {
        guard !isDismissed, mode == .barcode, !isLookingUpBarcode, notFoundBarcode == nil else { return }

        isLookingUpBarcode = true
        isReticleHighlighted = true
        detectedBarcodeLabel = code
        engine.setBarcodeScanningEnabled(false)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        FoodDatabaseManager.shared.lookupBarcode(code) { [weak self] item in
            DispatchQueue.main.async {
                guard let self = self, !self.isDismissed else { return }
                self.isLookingUpBarcode = false

                if let item = item, (item["hasEmptyMacros"] as? Bool) != true {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    self.finishWithPayload([
                        "type": "barcode_found",
                        "barcode": code,
                        "product": item
                    ])
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    self.isReticleHighlighted = false
                    let partialName = (item?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.notFoundSuggestedName = (partialName?.isEmpty == false) ? partialName : nil
                    self.notFoundPackWeightG = item?["packWeightG"] as? Double
                    self.notFoundBarcode = code
                }
            }
        }
    }

    private func runVisionOCR(cgImage: CGImage, orientation: CGImagePropertyOrientation) {
        engine.recognizeLabel(cgImage: cgImage, orientation: orientation) { [weak self] parsed in
            DispatchQueue.main.async {
                guard let self = self, !self.isDismissed else { return }
                self.isProcessingOCR = false

                guard let parsed = parsed else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    self.ocrErrorMessage = "Не удалось прочитать таблицу БЖУ на 100 г. Наведите камеру ближе и чётче или включите фонарик."
                    return
                }

                UINotificationFeedbackGenerator().notificationOccurred(.success)
                var payload: [String: Any] = [
                    "type": "ocr_label",
                    "cal100": parsed.cal100,
                    "p100": parsed.p100,
                    "f100": parsed.f100,
                    "c100": parsed.c100,
                    "kcalEstimated": parsed.kcalEstimated,
                    "source": "vision_ocr"
                ]
                if let pw = parsed.packWeightG ?? self.linkedPackWeightG { payload["packWeightG"] = pw }
                if let bc = self.linkedBarcode, !bc.isEmpty { payload["barcode"] = bc }
                if let sName = (parsed.suggestedName?.isEmpty == false ? parsed.suggestedName : self.linkedSuggestedName), !sName.isEmpty {
                    payload["suggestedName"] = sName
                }
                self.finishWithPayload(payload)
            }
        }
    }

    private func finishWithPayload(_ payload: [String: Any]) {
        shutdown()
        onComplete(payload)
    }
}

// MARK: - Camera Preview UIViewRepresentable

private final class PreviewContainerUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

private struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let onTapFocus: (CGPoint, CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapFocus: onTapFocus)
    }

    func makeUIView(context: Context) -> PreviewContainerUIView {
        let view = PreviewContainerUIView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        context.coordinator.previewView = view
        return view
    }

    func updateUIView(_ uiView: PreviewContainerUIView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
    }

    final class Coordinator: NSObject {
        weak var previewView: PreviewContainerUIView?
        let onTapFocus: (CGPoint, CGPoint) -> Void

        init(onTapFocus: @escaping (CGPoint, CGPoint) -> Void) {
            self.onTapFocus = onTapFocus
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = previewView else { return }
            let viewPt = gesture.location(in: view)
            let devPt = view.previewLayer.captureDevicePointConverted(fromLayerPoint: viewPt)
            onTapFocus(viewPt, devPt)
        }
    }
}

// MARK: - SwiftUI Scanner View

struct NativeFoodScannerView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm: NativeScannerViewModel
    @State private var selectedPhotoItem: PhotosPickerItem?

    private let accentHex: String
    private let showAiFeatures: Bool

    init(
        initialMode: NativeScannerMode = .barcode,
        initialBarcode: String? = nil,
        accentHex: String = "#C6D9B8",
        showAiFeatures: Bool = true,
        onResult: @escaping ([String: Any]) -> Void
    ) {
        self.accentHex = accentHex
        self.showAiFeatures = showAiFeatures
        _vm = StateObject(wrappedValue: NativeScannerViewModel(
            initialMode: initialMode,
            initialBarcode: initialBarcode,
            onComplete: { payload in
                onResult(payload)
            }
        ))
    }

    private var accentColor: Color { Color(hex: accentHex) }

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.03, blue: 0.04).ignoresSafeArea()

            if vm.cameraStatus == .authorized {
                CameraPreviewView(session: vm.engine.session) { viewPt, devPt in
                    vm.tapToFocus(viewPoint: viewPt, devicePoint: devPt)
                }
                .ignoresSafeArea()

                scannerDimmingMask
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            } else if vm.cameraStatus == .denied || vm.cameraStatus == .restricted {
                permissionDeniedView
            }

            if let tapPt = vm.focusTapPoint {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(accentColor, lineWidth: 1.8)
                    .frame(width: 68, height: 68)
                    .position(tapPt)
                    .transition(.scale.combined(with: .opacity))
                    .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 12)
                if vm.cameraStatus == .authorized {
                    viewfinderSection
                }
                Spacer(minLength: 12)
                bottomControls
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 14)

            if vm.isProcessingOCR {
                ocrBusyOverlay
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            vm.onAppear()
        }
        .onDisappear {
            vm.shutdown()
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem = newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self) {
                    vm.processGalleryImageData(data)
                }
                selectedPhotoItem = nil
            }
        }
    }

    // MARK: - Top Controls

    private var topBar: some View {
        HStack(spacing: 10) {
            Button(action: {
                vm.shutdown()
                dismiss()
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.14), lineWidth: 1))
            }

            Spacer(minLength: 4)

            modeCapsule

            Spacer(minLength: 4)

            Button(action: { vm.toggleTorch() }) {
                Image(systemName: vm.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(vm.isTorchOn ? accentColor : .white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle().stroke(
                            vm.isTorchOn ? accentColor.opacity(0.6) : Color.white.opacity(0.14),
                            lineWidth: 1
                        )
                    )
            }
            .opacity(vm.hasTorch && vm.cameraStatus == .authorized ? 1 : 0.35)
            .disabled(!vm.hasTorch || vm.cameraStatus != .authorized)
        }
    }

    private var modeCapsule: some View {
        HStack(spacing: 2) {
            modePillButton(title: "Штрихкод", target: .barcode)
            modePillButton(title: "Этикетка", target: .ocr)
        }
        .padding(3)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
    }

    private func modePillButton(title: String, target: NativeScannerMode) -> some View {
        let active = vm.mode == target
        return Button(action: { vm.switchMode(target) }) {
            Text(title)
                .font(.system(size: 12, weight: active ? .bold : .semibold))
                .foregroundColor(active ? .black : .white.opacity(0.82))
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(active ? accentColor : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: vm.mode)
    }

    // MARK: - Viewfinder & Status Banners

    private var reticleWidth: CGFloat {
        vm.mode == .barcode ? 290 : 300
    }

    private var reticleHeight: CGFloat {
        vm.mode == .barcode ? 164 : 265
    }

    private var scannerDimmingMask: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.42)
                RoundedRectangle(cornerRadius: 22)
                    .frame(width: min(reticleWidth, geo.size.width - 40), height: reticleHeight)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
        }
    }

    private var viewfinderSection: some View {
        VStack(spacing: 14) {
            if let bc = vm.linkedBarcode, vm.mode == .ocr {
                HStack(spacing: 6) {
                    Image(systemName: "link")
                        .font(.system(size: 11, weight: .bold))
                    Text("Штрихкод: \(bc)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(accentColor.opacity(0.55), lineWidth: 1))
            }

            ZStack {
                RoundedRectangle(cornerRadius: 22)
                    .stroke(
                        vm.isReticleHighlighted ? Color.green : accentColor.opacity(0.85),
                        lineWidth: vm.isReticleHighlighted ? 3 : 2
                    )
                    .frame(width: reticleWidth, height: reticleHeight)
                    .shadow(color: (vm.isReticleHighlighted ? Color.green : accentColor).opacity(0.35), radius: 12)
                    .animation(.easeOut(duration: 0.18), value: vm.isReticleHighlighted)

                if vm.isLookingUpBarcode, let code = vm.detectedBarcodeLabel {
                    HStack(spacing: 8) {
                        ProgressView()
                            .tint(.white)
                        Text("Штрихкод \(code)...")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.72), in: Capsule())
                }
            }

            if let nfCode = vm.notFoundBarcode {
                notFoundBanner(barcode: nfCode)
            } else if let errMsg = vm.ocrErrorMessage {
                ocrErrorBanner(message: errMsg)
            } else {
                Text(vm.mode == .barcode
                     ? "Наведи на штрихкод"
                     : "Наведи на таблицу КБЖУ")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(0.88))
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.52), in: Capsule())
            }
        }
    }

    private func notFoundBanner(barcode: String) -> some View {
        VStack(spacing: 10) {
            if let suggested = vm.notFoundSuggestedName, !suggested.isEmpty {
                VStack(spacing: 3) {
                    Text("Найден: \(suggested)")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    Text("Нет КБЖУ в базе — сфоткать этикетку?")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.78))
                        .multilineTextAlignment(.center)
                }
            } else {
                Text("Штрихкод \(barcode) не найден в базе — сфоткать этикетку КБЖУ?")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 8) {
                Button(action: { vm.switchToOcrWithNotFoundBarcode() }) {
                    Label("Этикетка КБЖУ", systemImage: "text.viewfinder")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(accentColor, in: RoundedRectangle(cornerRadius: 12))
                }

                Button(action: { vm.enterNotFoundBarcodeManually() }) {
                    Text("Вручную")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                }

                Button(action: { vm.resumeBarcodeScanning() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white.opacity(0.85))
                        .padding(10)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.18), lineWidth: 1))
        .frame(maxWidth: 340)
    }

    private func ocrErrorBanner(message: String) -> some View {
        VStack(spacing: 8) {
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)

            Button(action: { vm.ocrErrorMessage = nil }) {
                Text("Переснять")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(accentColor, in: Capsule())
            }
        }
        .padding(12)
        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.red.opacity(0.45), lineWidth: 1))
        .frame(maxWidth: 320)
    }

    // MARK: - Bottom Controls

    private var bottomControls: some View {
        VStack(spacing: 14) {
            if vm.mode == .ocr && vm.cameraStatus == .authorized {
                HStack(spacing: 34) {
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        VStack(spacing: 4) {
                            Image(systemName: "photo.on.rectangle")
                                .font(.system(size: 18, weight: .semibold))
                            Text("Галерея")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundColor(.white)
                        .frame(width: 60, height: 54)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.14), lineWidth: 1))
                    }

                    Button(action: { vm.captureAndRecognizeLabel() }) {
                        ZStack {
                            Circle()
                                .stroke(Color.white.opacity(0.9), lineWidth: 3.5)
                                .frame(width: 72, height: 72)
                            Circle()
                                .fill(accentColor)
                                .frame(width: 58, height: 58)
                        }
                    }
                    .disabled(vm.isProcessingOCR)

                    Button(action: { vm.toggleTorch() }) {
                        VStack(spacing: 4) {
                            Image(systemName: vm.isTorchOn ? "bolt.fill" : "bolt.slash")
                                .font(.system(size: 18, weight: .semibold))
                            Text("Свет")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundColor(vm.isTorchOn ? accentColor : .white)
                        .frame(width: 60, height: 54)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.14), lineWidth: 1))
                    }
                    .opacity(vm.hasTorch ? 1 : 0.4)
                    .disabled(!vm.hasTorch)
                }
            } else {
                HStack(spacing: 10) {
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        Label("Галерея", systemImage: "photo.on.rectangle")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                    }

                    if showAiFeatures {
                        Button(action: { vm.openFallbackAIPlate() }) {
                            HStack(spacing: 6) {
                                Image(systemName: "fork.knife.circle")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("Блюдо (ИИ)")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundColor(.white.opacity(0.88))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.10), in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                        }
                    }
                }
            }

            if showAiFeatures && vm.mode == .ocr && vm.cameraStatus == .authorized {
                Button(action: { vm.openFallbackAIPlate() }) {
                    HStack(spacing: 6) {
                        Image(systemName: "fork.knife.circle")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Блюдо (ИИ)")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.white.opacity(0.88))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.white.opacity(0.10), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                }
            }
        }
    }

    private var permissionDeniedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 36))
                .foregroundColor(accentColor)
            Text("Нет доступа к камере")
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(.white)
            Text("Разрешите доступ к камере в Настройках iPhone или выберите фото этикетки из галереи.")
                .font(.system(size: 13))
                .foregroundColor(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button(action: {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }) {
                Text("Открыть Настройки")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(accentColor, in: Capsule())
            }
        }
    }

    private var ocrBusyOverlay: some View {
        ZStack {
            Color.black.opacity(0.52).ignoresSafeArea()
            VStack(spacing: 10) {
                ProgressView()
                    .tint(accentColor)
                    .scaleEffect(1.2)
                Text("Читаем таблицу КБЖУ оффлайн...")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.16), lineWidth: 1))
        }
    }
}
