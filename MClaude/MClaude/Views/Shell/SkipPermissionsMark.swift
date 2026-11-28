import SwiftUI

/// Marks a session that runs with permission checks skipped: drawer row and session header,
/// right after the name (docs/design-claude-uplift.md → Skipping permissions → Marker).
struct SkipPermissionsMark: View {
    var body: some View {
        Image(systemName: "exclamationmark.shield.fill")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.danger)
            .accessibilityLabel("Permissions skipped")
    }
}
