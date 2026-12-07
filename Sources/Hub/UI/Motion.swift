import SwiftUI

/// Hub's one set of animation values. Curves and durations follow Emil Kowalski's animate skill;
/// add to this file rather than writing timing values inline.
enum Motion {
    /// Strong ease-out, cubic-bezier(0.23, 1, 0.32, 1), for things that appear, leave or change in place.
    static func easeOut(_ duration: Double = 0.2) -> Animation {
        .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    /// Constant motion, such as a download's progress.
    static let progress = Animation.linear(duration: 0.2)

    /// Fades in from slightly smaller. Under Reduce Motion, only fades.
    static func appear(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97, anchor: .top))
    }
}
