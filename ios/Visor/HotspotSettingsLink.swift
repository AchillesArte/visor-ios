import SwiftUI

/// Settings row that opens Personal Hotspot / glasses-hotspot setup.
/// The saved hotspot is shared by Live view and Wi-Fi gallery imports.
struct HotspotSettingsLink: View {
    @EnvironmentObject private var model: VisorModel

    var body: some View {
        NavigationLink {
            HotspotSettingsView(preview: model.livePreview)
        } label: {
            Label("Wi-Fi hotspot", systemImage: "personalhotspot")
        }
    }
}
