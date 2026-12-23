import CoreMotion
import SwiftUI

final class LevelMonitor: ObservableObject {
    @Published var rollAngle: Double = 0
    @Published var isLevel: Bool = true
    private let motionManager = CMMotionManager()

    func start() {
        guard motionManager.isAccelerometerAvailable, !motionManager.isAccelerometerActive else { return }
        motionManager.accelerometerUpdateInterval = 1.0 / 30.0
        motionManager.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let self, let acc = data?.acceleration else { return }
            let angle = atan2(acc.x, -acc.y)
            self.rollAngle = angle
            self.isLevel = abs(angle * 180 / .pi) < 1.5
        }
    }

    func stop() {
        motionManager.stopAccelerometerUpdates()
    }
}

enum CameraCaptureMode: String, CaseIterable {
    case video = "VIDEO"
    case photo = "ẢNH"
}

struct ContentView: View {
    @StateObject private var manager = DualCameraManager()
    @StateObject private var levelMonitor = LevelMonitor()

    @State private var captureMode: CameraCaptureMode = .photo
    @State private var pipDragOffset: CGSize = .zero
    @State private var pinchStartZoom: CGFloat = 1.0
    @State private var focusPoint: CGPoint?
    @State private var showFocusReticle = false
    @State private var showLastPhotoSheet = false
    @State private var showGridAndLevel = true

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .medium) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if manager.isSupported {
                GeometryReader { geo in
                    ZStack {
                        cameraCanvas(in: geo.size)
                            .gesture(
                                MagnificationGesture()
                                    .onChanged { value in
                                        manager.setZoom(pinchStartZoom * value)
                                    }
                                    .onEnded { _ in
                                        pinchStartZoom = manager.zoomFactor
                                    }
                            )

                        if showGridAndLevel {
                            gridAndLevelOverlay(in: geo.size)
                                .allowsHitTesting(false)
                        }

                        if showFocusReticle, let pt = focusPoint {
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(.yellow, lineWidth: 2)
                                .frame(width: 72, height: 72)
                                .position(pt)
                                .transition(.opacity)
                        }
                    }
                    .ignoresSafeArea()
                }
                .ignoresSafeArea()

                overlayControls

                if manager.countdownRemaining > 0 {
                    Text("\(manager.countdownRemaining)")
                        .font(.system(size: 96, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 12)
                        .transition(.scale.combined(with: .opacity))
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "camera.metering.unknown")
                        .font(.system(size: 56))
                        .foregroundStyle(.yellow)
                    Text("Không hỗ trợ Camera Đôi")
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    Text("Tính năng AVCaptureMultiCamSession yêu cầu iPhone XS / XR trở lên.")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }
        }
        .onAppear {
            manager.checkPermissionsAndStart()
            levelMonitor.start()
        }
        .onDisappear {
            manager.stopSession()
            levelMonitor.stop()
        }
        .sheet(isPresented: $showLastPhotoSheet) {
            if let image = manager.lastThumbnail {
                ZStack(alignment: .topTrailing) {
                    Color.black.ignoresSafeArea()
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Button {
                        showLastPhotoSheet = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cameraCanvas(in size: CGSize) -> some View {
        let primaryLayer = manager.isFrontPrimary ? manager.frontPreviewLayer : manager.backPreviewLayer
        let secondaryLayer = manager.isFrontPrimary ? manager.backPreviewLayer : manager.frontPreviewLayer

        switch manager.layout {
        case .pip:
            let pipSize = CGSize(width: 126, height: 214)
            let baseCenter = pipCenter(for: manager.pipCorner, in: size, pipSize: pipSize)

            ZStack {
                CameraPreviewView(previewLayer: primaryLayer)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        handleFocusTap(at: location, in: size)
                    }

                CameraPreviewView(previewLayer: secondaryLayer)
                    .frame(width: pipSize.width, height: pipSize.height)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(.white.opacity(0.85), lineWidth: 2)
                    )
                    .shadow(radius: 10)
                    .position(
                        x: baseCenter.x + pipDragOffset.width,
                        y: baseCenter.y + pipDragOffset.height
                    )
                    .onTapGesture {
                        triggerHaptic(.light)
                        manager.swapCameras()
                    }
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                pipDragOffset = value.translation
                            }
                            .onEnded { value in
                                let finalPoint = CGPoint(
                                    x: baseCenter.x + value.translation.width,
                                    y: baseCenter.y + value.translation.height
                                )
                                let snapped = nearestCorner(to: finalPoint, in: size)
                                triggerHaptic(.light)
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                                    manager.pipCorner = snapped
                                    pipDragOffset = .zero
                                }
                            }
                    )
            }

        case .split:
            VStack(spacing: 2) {
                CameraPreviewView(previewLayer: primaryLayer)
                CameraPreviewView(previewLayer: secondaryLayer)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                manager.swapCameras()
            }
        }
    }

    private func pipCenter(for corner: PiPCorner, in size: CGSize, pipSize: CGSize) -> CGPoint {
        let padX: CGFloat = 16 + pipSize.width / 2
        let padTop: CGFloat = 104 + pipSize.height / 2
        let padBottom: CGFloat = 180 + pipSize.height / 2

        switch corner {
        case .topLeft:
            return CGPoint(x: padX, y: padTop)
        case .topRight:
            return CGPoint(x: size.width - padX, y: padTop)
        case .bottomLeft:
            return CGPoint(x: padX, y: size.height - padBottom)
        case .bottomRight:
            return CGPoint(x: size.width - padX, y: size.height - padBottom)
        }
    }

    private func nearestCorner(to point: CGPoint, in size: CGSize) -> PiPCorner {
        let isLeft = point.x < size.width / 2
        let isTop = point.y < size.height / 2
        switch (isLeft, isTop) {
        case (true, true): return .topLeft
        case (false, true): return .topRight
        case (true, false): return .bottomLeft
        case (false, false): return .bottomRight
        }
    }

    private func handleFocusTap(at location: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let devicePoint = CGPoint(
            x: max(0, min(1, location.y / size.height)),
            y: max(0, min(1, 1.0 - (location.x / size.width)))
        )
        manager.focus(at: devicePoint)

        focusPoint = location
        withAnimation(.easeOut(duration: 0.15)) {
            showFocusReticle = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            withAnimation(.easeIn(duration: 0.25)) {
                showFocusReticle = false
            }
        }
    }

    private var overlayControls: some View {
        VStack {
            // Top bar
            HStack(spacing: 10) {
                Picker("Bố cục", selection: $manager.layout) {
                    ForEach(DualCamLayout.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))

                Spacer()

                if manager.isRecording {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(.red)
                            .frame(width: 10, height: 10)
                        Text(formatDuration(manager.recordingDuration))
                            .font(.system(.subheadline, design: .monospaced).bold())
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: Capsule())
                } else {
                    // Flash / Torch
                    Button {
                        manager.toggleTorch()
                    } label: {
                        Image(systemName: manager.isTorchOn ? "bolt.fill" : "bolt.slash")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(manager.isTorchOn ? .yellow : .white.opacity(0.85))
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.55), in: Circle())
                    }

                    // Timer (Off / 3s / 10s)
                    Button {
                        manager.cycleTimer()
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "timer")
                                .font(.system(size: 15, weight: .semibold))
                            if manager.timerDuration > 0 {
                                Text("\(manager.timerDuration)s")
                                    .font(.caption.bold())
                            }
                        }
                        .foregroundStyle(manager.timerDuration > 0 ? .yellow : .white.opacity(0.85))
                        .padding(.horizontal, manager.timerDuration > 0 ? 10 : 0)
                        .frame(minWidth: 38, minHeight: 38)
                        .background(.black.opacity(0.55), in: Capsule())
                    }

                    // Live Photo
                    Button {
                        manager.isLivePhotoEnabled.toggle()
                    } label: {
                        Image(systemName: manager.isLivePhotoEnabled ? "livephoto" : "livephoto.slash")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(manager.isLivePhotoEnabled ? .yellow : .white.opacity(0.85))
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                    .disabled(manager.isCapturingLivePhoto)

                    // Grid & Level toggle
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showGridAndLevel.toggle()
                        }
                    } label: {
                        Image(systemName: "grid")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(showGridAndLevel ? .yellow : .white.opacity(0.85))
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)

            if manager.isCapturingLivePhoto {
                Text("LIVE")
                    .font(.caption.bold())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.yellow, in: Capsule())
                    .padding(.top, 6)
            }

            if let message = manager.statusMessage {
                Text(message)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.75), in: Capsule())
                    .padding(.top, 8)
                    .transition(.opacity)
            }

            Spacer()

            // Zoom pills (1x / 2x)
            HStack(spacing: 12) {
                zoomButton(label: "1x", factor: 1.0)
                zoomButton(label: "2x", factor: 2.0)
            }
            .padding(.bottom, 14)

            // Single big shutter / record button (iPhone style)
            Button {
                triggerHaptic(.medium)
                if captureMode == .photo {
                    manager.triggerPhotoWithTimer()
                } else {
                    manager.toggleRecording()
                }
            } label: {
                ZStack {
                    Circle()
                        .stroke(.white, lineWidth: 4)
                        .frame(width: 78, height: 78)

                    if captureMode == .photo {
                        Circle()
                            .fill(.white)
                            .frame(width: 64, height: 64)
                    } else if manager.isRecording {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(.red)
                            .frame(width: 30, height: 30)
                    } else {
                        Circle()
                            .fill(.red)
                            .frame(width: 64, height: 64)
                    }
                }
            }
            .disabled(!manager.isSessionRunning || (captureMode == .photo && manager.isCapturingLivePhoto))
            .padding(.bottom, 14)

            // Bottom row: Thumbnail | VIDEO / ẢNH pill | Swap Camera
            HStack {
                // Last captured thumbnail
                Button {
                    if manager.lastThumbnail != nil {
                        triggerHaptic(.light)
                        showLastPhotoSheet = true
                    }
                } label: {
                    if let thumb = manager.lastThumbnail {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 48, height: 48)
                            .clipShape(Circle())
                            .overlay(
                                Circle()
                                    .stroke(.white.opacity(0.8), lineWidth: 1.5)
                            )
                    } else {
                        Circle()
                            .fill(.black.opacity(0.55))
                            .frame(width: 48, height: 48)
                            .overlay(
                                Image(systemName: "photo")
                                    .foregroundStyle(.white.opacity(0.5))
                            )
                    }
                }

                Spacer()

                // VIDEO | ẢNH mode pill switcher
                HStack(spacing: 4) {
                    ForEach(CameraCaptureMode.allCases, id: \.self) { mode in
                        Button {
                            guard !manager.isRecording else { return }
                            triggerHaptic(.light)
                            withAnimation(.easeInOut(duration: 0.2)) {
                                captureMode = mode
                            }
                        } label: {
                            Text(mode.rawValue)
                                .font(.footnote.bold())
                                .foregroundStyle(captureMode == mode ? .yellow : .white.opacity(0.8))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(
                                    captureMode == mode ? Color.white.opacity(0.16) : Color.clear,
                                    in: Capsule()
                                )
                        }
                    }
                }
                .padding(4)
                .background(.black.opacity(0.6), in: Capsule())

                Spacer()

                // Swap Primary/Secondary Camera
                Button {
                    triggerHaptic(.light)
                    manager.swapCameras()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .background(.black.opacity(0.55), in: Circle())
                }
                .disabled(!manager.isSessionRunning)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 22)
        }
    }

    private func zoomButton(label: String, factor: CGFloat) -> some View {
        let isSelected = abs(manager.zoomFactor - factor) < 0.25
        return Button {
            manager.setZoom(factor)
            pinchStartZoom = factor
        } label: {
            Text(label)
                .font(.caption.bold())
                .foregroundStyle(isSelected ? .yellow : .white)
                .frame(width: 36, height: 36)
                .background(.black.opacity(0.55), in: Circle())
        }
    }

    private func gridAndLevelOverlay(in size: CGSize) -> some View {
        ZStack {
            // 3x3 Rule-of-thirds grid
            Path { path in
                let colW = size.width / 3
                let rowH = size.height / 3
                for i in 1...2 {
                    let x = colW * CGFloat(i)
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }
                for i in 1...2 {
                    let y = rowH * CGFloat(i)
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
            }
            .stroke(.white.opacity(0.35), lineWidth: 0.75)

            // Horizontal Level line (yellow when level, white when tilted)
            Rectangle()
                .fill(levelMonitor.isLevel ? Color.yellow : Color.white.opacity(0.75))
                .frame(width: size.width * 0.46, height: levelMonitor.isLevel ? 2.0 : 1.2)
                .rotationEffect(.radians(levelMonitor.isLevel ? 0 : -levelMonitor.rollAngle))
                .animation(.easeOut(duration: 0.08), value: levelMonitor.rollAngle)
        }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let totalSeconds = Int(duration)
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
