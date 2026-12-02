import SwiftUI

/// Settings row that opens the hotspot route screen.
struct HotspotSettingsLink: View {
    @EnvironmentObject private var model: VisorModel

    var body: some View {
        NavigationLink("Wi-Fi and hotspot") { HotspotSettingsView(preview: model.livePreview) }
    }
}
