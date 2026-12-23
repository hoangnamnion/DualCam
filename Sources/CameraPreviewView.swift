import AVFoundation
import SwiftUI

struct CameraPreviewView: UIViewRepresentable {
    let previewLayer: AVCaptureVideoPreviewLayer?

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        uiView.setPreviewLayer(previewLayer)
    }
}

final class PreviewContainerView: UIView {
    private var currentLayer: AVCaptureVideoPreviewLayer?

    func setPreviewLayer(_ layer: AVCaptureVideoPreviewLayer?) {
        guard currentLayer !== layer else {
            currentLayer?.frame = bounds
            return
        }
        currentLayer?.removeFromSuperlayer()
        currentLayer = layer
        if let layer {
            layer.frame = bounds
            layer.videoGravity = .resizeAspectFill
            self.layer.addSublayer(layer)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        currentLayer?.frame = bounds
    }
}
