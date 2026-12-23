import AVFoundation
import CoreImage
import Photos
import SwiftUI
import UIKit

enum DualCamLayout: String, CaseIterable {
    case pip = "PiP"
    case split = "Chia đôi"
}

enum PiPCorner: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
}

final class DualCameraManager: NSObject, ObservableObject {
    @Published var isSupported = AVCaptureMultiCamSession.isMultiCamSupported
    @Published var isSessionRunning = false
    @Published var isRecording = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var layout: DualCamLayout = .pip
    @Published var pipCorner: PiPCorner = .topRight
    @Published var isFrontPrimary = false
    @Published var isLivePhotoEnabled = true
    @Published var isCapturingLivePhoto = false
    @Published var isTorchOn = false
    @Published var zoomFactor: CGFloat = 1.0
    @Published var timerDuration: Int = 0
    @Published var countdownRemaining: Int = 0
    @Published var lastThumbnail: UIImage?
    @Published var statusMessage: String?

    private var backCameraDevice: AVCaptureDevice?
    private var countdownTimer: Timer?

    let session = AVCaptureMultiCamSession()
    private let sessionQueue = DispatchQueue(label: "com.dualcam.sessionQueue")
    private let videoOutputQueue = DispatchQueue(label: "com.dualcam.videoOutputQueue")

    private var backVideoOutput = AVCaptureVideoDataOutput()
    private var frontVideoOutput = AVCaptureVideoDataOutput()
    private var audioOutput = AVCaptureAudioDataOutput()

    private(set) var backPreviewLayer: AVCaptureVideoPreviewLayer?
    private(set) var frontPreviewLayer: AVCaptureVideoPreviewLayer?

    // Latest frames for compositing photo/video
    private let frameLock = NSLock()
    private var latestBackBuffer: CVPixelBuffer?
    private var latestFrontBuffer: CVPixelBuffer?

    // Video recording state
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var isWritingSessionStarted = false
    private var currentVideoURL: URL?
    private var recordingTimer: Timer?
    private var recordingStartDate: Date?

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var outputSize = CGSize(width: 1080, height: 1920)

    // Live Photo capture state
    private var liveAssetWriter: AVAssetWriter?
    private var liveVideoInput: AVAssetWriterInput?
    private var liveAudioInput: AVAssetWriterInput?
    private var livePixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var liveMetadataInput: AVAssetWriterInput?
    private var liveMetadataAdaptor: AVAssetWriterInputMetadataAdaptor?
    private var liveSessionStarted = false
    private var liveStartPTS: CMTime?
    private var liveStillTimeWritten = false
    private var livePhotoURL: URL?
    private var liveVideoURL: URL?
    private let livePhotoDuration: Double = 2.5

    override init() {
        super.init()
    }

    func checkPermissionsAndStart() {
        guard isSupported else {
            DispatchQueue.main.async {
                self.statusMessage = "Thiết bị này không hỗ trợ quay 2 camera cùng lúc (cần iPhone XS/XR trở lên)."
            }
            return
        }

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            requestMicAndConfigure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    self.requestMicAndConfigure()
                } else {
                    DispatchQueue.main.async {
                        self.statusMessage = "Vui lòng cấp quyền Camera trong Cài đặt."
                    }
                }
            }
        default:
            DispatchQueue.main.async {
                self.statusMessage = "Vui lòng cấp quyền Camera trong Cài đặt."
            }
        }
    }

    private func requestMicAndConfigure() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            self.sessionQueue.async {
                self.configureSession()
            }
        }
    }

    private func configureSession() {
        if isSessionRunning { return }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // 1. Back Camera
        guard let backCamera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let backInput = try? AVCaptureDeviceInput(device: backCamera),
              session.canAddInput(backInput) else {
            DispatchQueue.main.async {
                self.statusMessage = "Không thể khởi tạo Camera sau."
            }
            return
        }
        self.backCameraDevice = backCamera
        if let maxBackDims = selectMaxMultiCamFormat(for: backCamera) {
            let portraitWidth = CGFloat(min(maxBackDims.width, maxBackDims.height))
            let portraitHeight = CGFloat(max(maxBackDims.width, maxBackDims.height))
            outputSize = CGSize(width: portraitWidth, height: portraitHeight)
        }
        session.addInputWithNoConnections(backInput)

        // 2. Front Camera
        guard let frontCamera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let frontInput = try? AVCaptureDeviceInput(device: frontCamera),
              session.canAddInput(frontInput) else {
            DispatchQueue.main.async {
                self.statusMessage = "Không thể khởi tạo Camera trước."
            }
            return
        }
        _ = selectMaxMultiCamFormat(for: frontCamera)
        session.addInputWithNoConnections(frontInput)

        // 3. Audio Input (optional)
        if let audioDevice = AVCaptureDevice.default(for: .audio),
           let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(audioInput) {
            session.addInputWithNoConnections(audioInput)
            if session.canAddOutput(audioOutput) {
                session.addOutputWithNoConnections(audioOutput)
                audioOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)
                if let audioPort = audioInput.ports(for: .audio, sourceDeviceType: audioDevice.deviceType, sourceDevicePosition: .unspecified).first {
                    let audioConn = AVCaptureConnection(inputPorts: [audioPort], output: audioOutput)
                    if session.canAddConnection(audioConn) {
                        session.addConnection(audioConn)
                    }
                }
            }
        }

        // 4. Video Data Outputs
        backVideoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        backVideoOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)
        if session.canAddOutput(backVideoOutput) {
            session.addOutputWithNoConnections(backVideoOutput)
        }

        frontVideoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        frontVideoOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)
        if session.canAddOutput(frontVideoOutput) {
            session.addOutputWithNoConnections(frontVideoOutput)
        }

        // 5. Connect Back Camera -> Data Output + Preview Layer
        if let backPort = backInput.ports(for: .video, sourceDeviceType: backCamera.deviceType, sourceDevicePosition: .back).first {
            let backDataConn = AVCaptureConnection(inputPorts: [backPort], output: backVideoOutput)
            if session.canAddConnection(backDataConn) {
                session.addConnection(backDataConn)
                backDataConn.videoOrientation = .portrait
            }

            let backLayer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
            backLayer.videoGravity = .resizeAspectFill
            let backPreviewConn = AVCaptureConnection(inputPort: backPort, videoPreviewLayer: backLayer)
            if session.canAddConnection(backPreviewConn) {
                session.addConnection(backPreviewConn)
                backPreviewConn.videoOrientation = .portrait
            }
            self.backPreviewLayer = backLayer
        }

        // 6. Connect Front Camera -> Data Output + Preview Layer
        if let frontPort = frontInput.ports(for: .video, sourceDeviceType: frontCamera.deviceType, sourceDevicePosition: .front).first {
            let frontDataConn = AVCaptureConnection(inputPorts: [frontPort], output: frontVideoOutput)
            if session.canAddConnection(frontDataConn) {
                session.addConnection(frontDataConn)
                frontDataConn.videoOrientation = .portrait
                frontDataConn.isVideoMirrored = true
            }

            let frontLayer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
            frontLayer.videoGravity = .resizeAspectFill
            let frontPreviewConn = AVCaptureConnection(inputPort: frontPort, videoPreviewLayer: frontLayer)
            if session.canAddConnection(frontPreviewConn) {
                session.addConnection(frontPreviewConn)
                frontPreviewConn.videoOrientation = .portrait
                frontPreviewConn.automaticallyAdjustsVideoMirroring = false
                frontPreviewConn.isVideoMirrored = true
            }
            self.frontPreviewLayer = frontLayer
        }

        session.startRunning()
        DispatchQueue.main.async {
            self.isSessionRunning = self.session.isRunning
        }
    }

    private func selectMaxMultiCamFormat(for device: AVCaptureDevice) -> CMVideoDimensions? {
        let multiCamFormats = device.formats.filter { $0.isMultiCamSupported }
        guard let bestFormat = multiCamFormats.max(by: { lhs, rhs in
            let lDim = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let rDim = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            let lPixels = Int64(lDim.width) * Int64(lDim.height)
            let rPixels = Int64(rDim.width) * Int64(rDim.height)
            if lPixels != rPixels {
                return lPixels < rPixels
            }
            let lFps = lhs.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            let rFps = rhs.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            return lFps < rFps
        }) else {
            return nil
        }

        do {
            try device.lockForConfiguration()
            device.activeFormat = bestFormat
            device.unlockForConfiguration()
            return CMVideoFormatDescriptionGetDimensions(bestFormat.formatDescription)
        } catch {
            return nil
        }
    }

    func stopSession() {
        sessionQueue.async {
            if self.session.isRunning {
                self.session.stopRunning()
                DispatchQueue.main.async {
                    self.isSessionRunning = false
                }
            }
        }
    }

    func swapCameras() {
        DispatchQueue.main.async {
            self.isFrontPrimary.toggle()
        }
    }

    func toggleTorch() {
        sessionQueue.async {
            guard let device = self.backCameraDevice, device.hasTorch else {
                self.showTransientMessage("Camera không hỗ trợ đèn Flash.")
                return
            }
            do {
                try device.lockForConfiguration()
                let newState = !self.isTorchOn
                device.torchMode = newState ? .on : .off
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.isTorchOn = newState
                }
            } catch {
                self.showTransientMessage("Không thể bật/tắt Flash.")
            }
        }
    }

    func setZoom(_ factor: CGFloat) {
        sessionQueue.async {
            guard let device = self.backCameraDevice else { return }
            let clamped = max(1.0, min(factor, min(device.activeFormat.videoMaxZoomFactor, 6.0)))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.zoomFactor = clamped
                }
            } catch {}
        }
    }

    func focus(at devicePoint: CGPoint) {
        sessionQueue.async {
            guard let device = self.backCameraDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .autoExpose
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func cycleTimer() {
        switch timerDuration {
        case 0: timerDuration = 3
        case 3: timerDuration = 10
        default: timerDuration = 0
        }
    }

    func triggerPhotoWithTimer() {
        if countdownRemaining > 0 {
            countdownTimer?.invalidate()
            countdownTimer = nil
            countdownRemaining = 0
            return
        }

        if timerDuration == 0 {
            captureDualPhoto()
            return
        }

        countdownRemaining = timerDuration
        countdownTimer?.invalidate()
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            if self.countdownRemaining > 1 {
                self.countdownRemaining -= 1
            } else {
                timer.invalidate()
                self.countdownTimer = nil
                self.countdownRemaining = 0
                self.captureDualPhoto()
            }
        }
    }

    // MARK: - Dual Photo & Dual Live Photo Capture

    func captureDualPhoto() {
        if isLivePhotoEnabled {
            captureDualLivePhoto()
        } else {
            captureStandardDualPhoto()
        }
    }

    private func captureStandardDualPhoto() {
        videoOutputQueue.async {
            self.frameLock.lock()
            let back = self.latestBackBuffer
            let front = self.latestFrontBuffer
            self.frameLock.unlock()

            guard let backBuf = back, let frontBuf = front,
                  let composited = self.compositeImage(back: backBuf, front: frontBuf),
                  let cgImage = self.ciContext.createCGImage(composited, from: CGRect(origin: .zero, size: self.outputSize)) else {
                self.showTransientMessage("Chưa sẵn sàng chụp ảnh.")
                return
            }

            let uiImage = UIImage(cgImage: cgImage)
            DispatchQueue.main.async {
                self.lastThumbnail = uiImage
            }
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    self.showTransientMessage("Cần quyền lưu ảnh vào Thư viện.")
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAsset(from: uiImage)
                }) { success, _ in
                    self.showTransientMessage(success ? "Đã lưu ảnh kép vào Thư viện!" : "Lỗi khi lưu ảnh.")
                }
            }
        }
    }

    private func captureDualLivePhoto() {
        videoOutputQueue.async {
            guard self.liveAssetWriter == nil, !self.isRecording else { return }

            self.frameLock.lock()
            let back = self.latestBackBuffer
            let front = self.latestFrontBuffer
            self.frameLock.unlock()

            guard let backBuf = back, let frontBuf = front,
                  let composited = self.compositeImage(back: backBuf, front: frontBuf),
                  let cgImage = self.ciContext.createCGImage(composited, from: CGRect(origin: .zero, size: self.outputSize)) else {
                self.showTransientMessage("Chưa sẵn sàng chụp Live Photo.")
                return
            }

            let uiPreview = UIImage(cgImage: cgImage)
            DispatchQueue.main.async {
                self.lastThumbnail = uiPreview
            }

            let assetID = UUID().uuidString
            let photoURL = FileManager.default.temporaryDirectory.appendingPathComponent("DualLive_\(assetID).jpg")
            let videoURL = FileManager.default.temporaryDirectory.appendingPathComponent("DualLive_\(assetID).mov")

            guard LivePhotoAssembler.writePairedJPEG(cgImage: cgImage, assetIdentifier: assetID, to: photoURL) else {
                self.showTransientMessage("Không thể tạo ảnh Live Photo.")
                return
            }

            do {
                let writer = try AVAssetWriter(outputURL: videoURL, fileType: .mov)
                writer.metadata = [LivePhotoAssembler.makeContentIdentifierMetadata(assetIdentifier: assetID)]

                let pixelCount = Int(self.outputSize.width * self.outputSize.height)
                let bitrate = max(10_000_000, pixelCount * 5)
                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.hevc,
                    AVVideoWidthKey: Int(self.outputSize.width),
                    AVVideoHeightKey: Int(self.outputSize.height),
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: bitrate,
                    ],
                ]
                let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                vInput.expectsMediaDataInRealTime = true

                let adaptorAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: Int(self.outputSize.width),
                    kCVPixelBufferHeightKey as String: Int(self.outputSize.height),
                ]
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: vInput,
                    sourcePixelBufferAttributes: adaptorAttrs
                )
                if writer.canAdd(vInput) { writer.add(vInput) }

                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVNumberOfChannelsKey: 1,
                    AVSampleRateKey: 44100,
                    AVEncoderBitRateKey: 64000,
                ]
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                aInput.expectsMediaDataInRealTime = true
                if writer.canAdd(aInput) { writer.add(aInput) }

                if let (mInput, mAdaptor) = LivePhotoAssembler.makeStillImageTimeMetadataAdaptor(),
                   writer.canAdd(mInput) {
                    writer.add(mInput)
                    self.liveMetadataInput = mInput
                    self.liveMetadataAdaptor = mAdaptor
                }

                writer.startWriting()

                self.liveAssetWriter = writer
                self.liveVideoInput = vInput
                self.liveAudioInput = aInput
                self.livePixelBufferAdaptor = adaptor
                self.liveSessionStarted = false
                self.liveStartPTS = nil
                self.liveStillTimeWritten = false
                self.livePhotoURL = photoURL
                self.liveVideoURL = videoURL

                DispatchQueue.main.async {
                    self.isCapturingLivePhoto = true
                }
            } catch {
                try? FileManager.default.removeItem(at: photoURL)
                self.showTransientMessage("Lỗi Live Photo: \(error.localizedDescription)")
            }
        }
    }

    private func finishDualLivePhoto() {
        guard let writer = liveAssetWriter else { return }
        liveVideoInput?.markAsFinished()
        liveAudioInput?.markAsFinished()
        liveMetadataInput?.markAsFinished()

        let photoURL = livePhotoURL
        let videoURL = liveVideoURL

        liveAssetWriter = nil
        liveVideoInput = nil
        liveAudioInput = nil
        livePixelBufferAdaptor = nil
        liveMetadataInput = nil
        liveMetadataAdaptor = nil
        liveSessionStarted = false
        liveStartPTS = nil
        liveStillTimeWritten = false
        livePhotoURL = nil
        liveVideoURL = nil

        DispatchQueue.main.async {
            self.isCapturingLivePhoto = false
        }

        writer.finishWriting {
            guard let pURL = photoURL, let vURL = videoURL else { return }
            LivePhotoAssembler.saveLivePhoto(photoURL: pURL, videoURL: vURL) { success in
                self.showTransientMessage(success ? "Đã lưu Live Photo kép vào Thư viện!" : "Lỗi khi lưu Live Photo.")
            }
        }
    }

    // MARK: - Dual Video Recording

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        videoOutputQueue.async {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("DualCam_\(UUID().uuidString).mov")
            self.currentVideoURL = tempURL

            do {
                let writer = try AVAssetWriter(outputURL: tempURL, fileType: .mov)

                let pixelCount = Int(self.outputSize.width * self.outputSize.height)
                let bitrate = max(12_000_000, pixelCount * 6)
                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.hevc,
                    AVVideoWidthKey: Int(self.outputSize.width),
                    AVVideoHeightKey: Int(self.outputSize.height),
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: bitrate,
                    ],
                ]
                let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                vInput.expectsMediaDataInRealTime = true

                let adaptorAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: Int(self.outputSize.width),
                    kCVPixelBufferHeightKey as String: Int(self.outputSize.height),
                ]
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: vInput,
                    sourcePixelBufferAttributes: adaptorAttrs
                )

                if writer.canAdd(vInput) { writer.add(vInput) }

                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVNumberOfChannelsKey: 1,
                    AVSampleRateKey: 44100,
                    AVEncoderBitRateKey: 64000,
                ]
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                aInput.expectsMediaDataInRealTime = true
                if writer.canAdd(aInput) { writer.add(aInput) }

                writer.startWriting()

                self.assetWriter = writer
                self.videoWriterInput = vInput
                self.audioWriterInput = aInput
                self.pixelBufferAdaptor = adaptor
                self.isWritingSessionStarted = false

                DispatchQueue.main.async {
                    self.isRecording = true
                    self.recordingStartDate = Date()
                    self.recordingDuration = 0
                    self.recordingTimer?.invalidate()
                    self.recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
                        if let start = self.recordingStartDate {
                            self.recordingDuration = Date().timeIntervalSince(start)
                        }
                    }
                }
            } catch {
                self.showTransientMessage("Không thể bắt đầu quay: \(error.localizedDescription)")
            }
        }
    }

    private func stopRecording() {
        DispatchQueue.main.async {
            self.isRecording = false
            self.recordingTimer?.invalidate()
            self.recordingTimer = nil
        }

        videoOutputQueue.async {
            guard let writer = self.assetWriter else { return }
            self.videoWriterInput?.markAsFinished()
            self.audioWriterInput?.markAsFinished()

            writer.finishWriting {
                let url = self.currentVideoURL
                self.assetWriter = nil
                self.videoWriterInput = nil
                self.audioWriterInput = nil
                self.pixelBufferAdaptor = nil
                self.isWritingSessionStarted = false

                guard let videoURL = url else { return }
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                    guard status == .authorized || status == .limited else {
                        self.showTransientMessage("Cần quyền lưu video vào Thư viện.")
                        return
                    }
                    PHPhotoLibrary.shared().performChanges({
                        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL)
                    }) { success, _ in
                        try? FileManager.default.removeItem(at: videoURL)
                        self.showTransientMessage(success ? "Đã lưu video kép vào Thư viện!" : "Lỗi khi lưu video.")
                    }
                }
            }
        }
    }

    // MARK: - Compositing

    private func compositeImage(back: CVPixelBuffer, front: CVPixelBuffer) -> CIImage? {
        let backCI = CIImage(cvPixelBuffer: back)
        let frontCI = CIImage(cvPixelBuffer: front)

        let primary = isFrontPrimary ? frontCI : backCI
        let secondary = isFrontPrimary ? backCI : frontCI

        let canvasRect = CGRect(origin: .zero, size: outputSize)

        switch layout {
        case .pip:
            let fullPrimary = aspectFill(primary, into: canvasRect)
            let pipWidth = outputSize.width * 0.34
            let pipHeight = pipWidth * (16.0 / 9.0)
            let marginX: CGFloat = outputSize.width * 0.04
            let marginTop: CGFloat = outputSize.height * 0.09
            let marginBottom: CGFloat = outputSize.height * 0.14

            let pipX: CGFloat
            let pipY: CGFloat
            switch pipCorner {
            case .topLeft:
                pipX = marginX
                pipY = outputSize.height - pipHeight - marginTop
            case .topRight:
                pipX = outputSize.width - pipWidth - marginX
                pipY = outputSize.height - pipHeight - marginTop
            case .bottomLeft:
                pipX = marginX
                pipY = marginBottom
            case .bottomRight:
                pipX = outputSize.width - pipWidth - marginX
                pipY = marginBottom
            }

            let pipRect = CGRect(x: pipX, y: pipY, width: pipWidth, height: pipHeight)
            let pipSecondary = aspectFill(secondary, into: pipRect)
            return pipSecondary.composited(over: fullPrimary).cropped(to: canvasRect)

        case .split:
            let halfHeight = outputSize.height / 2.0
            let topRect = CGRect(x: 0, y: halfHeight, width: outputSize.width, height: halfHeight)
            let bottomRect = CGRect(x: 0, y: 0, width: outputSize.width, height: halfHeight)
            let topImg = aspectFill(primary, into: topRect)
            let bottomImg = aspectFill(secondary, into: bottomRect)
            return topImg.composited(over: bottomImg).cropped(to: canvasRect)
        }
    }

    private func aspectFill(_ image: CIImage, into target: CGRect) -> CIImage {
        let src = image.extent
        guard src.width > 0, src.height > 0 else { return image }
        let scale = max(target.width / src.width, target.height / src.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = target.midX - scaled.extent.midX
        let dy = target.midY - scaled.extent.midY
        return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: target)
    }

    private func showTransientMessage(_ message: String) {
        DispatchQueue.main.async {
            self.statusMessage = message
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if self.statusMessage == message {
                    self.statusMessage = nil
                }
            }
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & Audio

extension DualCameraManager: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output == backVideoOutput, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            frameLock.lock()
            latestBackBuffer = pixelBuffer
            let front = latestFrontBuffer
            frameLock.unlock()

            if isRecording, let frontBuf = front {
                appendVideoFrame(back: pixelBuffer, front: frontBuf, sampleBuffer: sampleBuffer)
            }
            if liveAssetWriter != nil, let frontBuf = front {
                appendLivePhotoFrame(back: pixelBuffer, front: frontBuf, sampleBuffer: sampleBuffer)
            }
        } else if output == frontVideoOutput, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            frameLock.lock()
            latestFrontBuffer = pixelBuffer
            frameLock.unlock()
        } else if output == audioOutput {
            if isRecording, isWritingSessionStarted, let aInput = audioWriterInput, aInput.isReadyForMoreMediaData {
                aInput.append(sampleBuffer)
            }
            if liveAssetWriter != nil, liveSessionStarted, let laInput = liveAudioInput, laInput.isReadyForMoreMediaData {
                laInput.append(sampleBuffer)
            }
        }
    }

    private func appendLivePhotoFrame(back: CVPixelBuffer, front: CVPixelBuffer, sampleBuffer: CMSampleBuffer) {
        guard let writer = liveAssetWriter,
              let vInput = liveVideoInput,
              let adaptor = livePixelBufferAdaptor,
              let pool = adaptor.pixelBufferPool else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !liveSessionStarted {
            writer.startSession(atSourceTime: pts)
            liveSessionStarted = true
            liveStartPTS = pts
        }

        if !liveStillTimeWritten, let mAdaptor = liveMetadataAdaptor, let mInput = liveMetadataInput, mInput.isReadyForMoreMediaData {
            LivePhotoAssembler.appendStillImageTime(to: mAdaptor, at: pts)
            liveStillTimeWritten = true
        }

        if let start = liveStartPTS, CMTimeGetSeconds(CMTimeSubtract(pts, start)) >= livePhotoDuration {
            finishDualLivePhoto()
            return
        }

        guard vInput.isReadyForMoreMediaData else { return }

        var outputBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outputBuffer)
        guard let targetBuffer = outputBuffer,
              let composited = compositeImage(back: back, front: front) else { return }

        ciContext.render(composited, to: targetBuffer)
        adaptor.append(targetBuffer, withPresentationTime: pts)
    }

    private func appendVideoFrame(back: CVPixelBuffer, front: CVPixelBuffer, sampleBuffer: CMSampleBuffer) {
        guard let writer = assetWriter,
              let vInput = videoWriterInput,
              let adaptor = pixelBufferAdaptor,
              let pool = adaptor.pixelBufferPool else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !isWritingSessionStarted {
            writer.startSession(atSourceTime: pts)
            isWritingSessionStarted = true
        }

        guard vInput.isReadyForMoreMediaData else { return }

        var outputBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outputBuffer)
        guard let targetBuffer = outputBuffer,
              let composited = compositeImage(back: back, front: front) else { return }

        ciContext.render(composited, to: targetBuffer)
        adaptor.append(targetBuffer, withPresentationTime: pts)
    }
}
