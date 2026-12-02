import SwiftUI

@main
struct VisorApp: App {
    @StateObject private var model = VisorModel()
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(model).environmentObject(model.status)
            .task { model.connectIfAvailable(); await CompanionNotice.requestPermission() } }
    }
}
