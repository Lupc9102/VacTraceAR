import SwiftUI
@preconcurrency import RealityKit
@preconcurrency import ARKit

struct ARViewContainer: UIViewRepresentable {
    let manager: ARSessionManager

    func makeCoordinator() -> Coordinator {
        Coordinator(manager: manager)
    }

    func makeUIView(context: Context) -> ARView {
        let arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        arView.renderOptions.insert([.disablePersonOcclusion, .disableMotionBlur, .disableDepthOfField])

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        arView.addGestureRecognizer(tap)

        let rotate = UIRotationGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleRotation(_:)))
        arView.addGestureRecognizer(rotate)

        manager.attach(arView: arView)
        return arView
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject {
        private let manager: ARSessionManager

        init(manager: ARSessionManager) {
            self.manager = manager
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view = gesture.view else { return }
            let point = gesture.location(in: view)
            manager.handleTap(at: point)
        }

        @objc func handleRotation(_ gesture: UIRotationGestureRecognizer) {
            if gesture.state == .changed {
                let delta = Float(gesture.rotation)
                gesture.rotation = 0
                manager.handleRotationGesture(deltaRadians: delta)
            }
        }
    }
}
