import SwiftUI
import UIKit

@main
struct CartogramApp: App {
    @StateObject private var viewModel = GeneratorViewModel()
    @AppStorage("hasSeenWelcome") private var hasSeenWelcome = false

    init() {
        RatingPrompt.shared.noteLaunch()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if hasSeenWelcome {
                    ContentView(viewModel: viewModel)
                } else {
                    WelcomeView {
                        withAnimation {
                            hasSeenWelcome = true
                        }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                RatingPrompt.shared.cancelPending()
            }
        }
    }
}
