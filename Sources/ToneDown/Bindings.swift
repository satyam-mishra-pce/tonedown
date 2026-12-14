import SwiftUI

extension Binding where Value == Double {
    /// Snaps writes to a multiple of `step`. Unlike `Slider(step:)`, this
    /// doesn't draw a row of tick marks under the slider.
    func rounded(to step: Double) -> Binding<Double> {
        Binding(get: { wrappedValue }, set: { wrappedValue = ($0 / step).rounded() * step })
    }
}
