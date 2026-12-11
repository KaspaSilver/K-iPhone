import SwiftUI

/// The one colour of every message bubble you sent - 1:1, group and public room alike: a deep teal,
/// so white text on it clears WCAG AA (the Kaspa teal itself read as a pale green wash).
enum OutgoingBubble {
    static let color = Color(red: 22 / 255, green: 115 / 255, blue: 104 / 255)
    /// A darker shade of it, the far end of the payment card's gradient: solid, so white text keeps its contrast on a
    /// white page (audit 2026-12-10-2 L14; a faded copy of `color` before).
    static let deepColor = Color(red: 16 / 255, green: 92 / 255, blue: 83 / 255)
}
