import SwiftUI

/// Compatibility wrapper forwarding to the unified `RegionEffectOverlay`.
struct BlurRegionOverlay: View {
    @Bindable var coordinator: EditorCoordinator

    var body: some View {
        RegionEffectOverlay(coordinator: coordinator)
    }
}
