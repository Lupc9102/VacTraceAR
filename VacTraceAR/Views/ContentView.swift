import SwiftUI

struct ContentView: View {
    @StateObject private var manager = ARSessionManager()

    var body: some View {
        ZStack {
            ARViewContainer(manager: manager)
                .ignoresSafeArea()

            switch manager.stage {
            case .scanningFloor:
                ScanOverlayView(manager: manager)
            case .configuringHead:
                HeadSetupView(manager: manager)
            case .vacuuming:
                VacuumHUDView(manager: manager)
            case .summary:
                SummaryView(manager: manager)
            }
        }
        .statusBarHidden(manager.stage == .vacuuming)
    }
}
