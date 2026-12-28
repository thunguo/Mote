import SwiftUI

#if os(iOS)
@main
struct MoteIOSApp: App {
    @StateObject private var session = MoteClientSession()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if session.isPairedConnectedShellVisible {
                    MainTabShellView(session: session)
                } else {
                    PairingView(session: session)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: session.isPairedConnectedShellVisible)
            .onAppear {
                session.autoConnectIfPaired()
            }
            .onChange(of: scenePhase) { _, newPhase in
                switch newPhase {
                case .active:
                    session.handleSceneBecameActive()
                case .background:
                    session.handleSceneEnteredBackground()
                default:
                    break
                }
            }
        }
    }
}
#endif
