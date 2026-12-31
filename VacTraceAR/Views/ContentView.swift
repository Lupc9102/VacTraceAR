import SwiftUI

struct ContentView: View {
    @StateObject private var manager = ARSessionManager()

    var body: some View {
        ZStack {
            if manager.stage == .scanningFloor {
                RoomPlanScanView(manager: manager)
            } else {
                // Keep RealityKit `ARView` mounted continuously across Draw Box -> Vacuum -> Summary
                // sharing the EXACT same `ARSession` that RoomPlan scanned in!
                ARViewContainer(manager: manager)
                    .ignoresSafeArea()

                switch manager.stage {
                case .scanningFloor:
                    EmptyView()
                case .aligningFloor:
                    AlignFloorView(manager: manager)
                case .drawingHeadBox:
                    DrawHeadBoxView(manager: manager)
                case .vacuuming:
                    VacuumHUDView(manager: manager)
                case .summary:
                    SummaryView(manager: manager)
                }
            }
        }
        .statusBarHidden(manager.stage == .vacuuming)
    }
}
