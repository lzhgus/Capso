// App/Sources/Support/LiquidGlass.swift
import SwiftUI

extension View {
    /// Apple's Liquid Glass on macOS 26 and later, the closest material before.
    @ViewBuilder
    func liquidGlass<S: Shape>(in shape: S) -> some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
#else
        self.background(.ultraThinMaterial, in: shape)
#endif
    }
}
