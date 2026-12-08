import SwiftUI

@main
struct CarToolsApp: App {
    @StateObject private var model = CarToolsModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
    }
}
