import SwiftUI

/// The Talk screen (docs/plan-watch-app.md → Talk): recording time, your words as they're
/// transcribed on the Mac, and Send. Cancel discards the talk.
struct TalkView: View {
    let model: TalkModel
    /// Sent (or queued): the text and status. Called before the screen closes.
    let onSent: (String, String) -> Void
    /// Couldn't send: the transcript so far (Compose's retry suggestion).
    let onFailed: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    statusRow
                    content
                    // Room for the Send button, so the last line and any message sit above it.
                    Color.clear.frame(height: 52).id("end")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.transcript) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button { model.cancel(); dismiss() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Cancel")
            }
            if showsSend {
                ToolbarItem(placement: .bottomBar) {
                    Button(action: send) {
                        HStack {
                            Spacer()
                            if model.phase == .sending { ProgressView().frame(width: 16, height: 16) } else { Text("Send") }
                            Spacer()
                        }
                    }
                    .tint(WatchTheme.clay)
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .disabled(model.phase == .sending || model.phase == .starting)
                }
            }
        }
        .task { await model.begin() }
        // Leaving the screen any other way discards the talk.
        .onDisappear { if model.phase != .done { model.cancel() } }
        .onChange(of: scenePhase) { _, phase in
            model.appState(phase == .active ? "active" : phase == .inactive ? "inactive" : "background")
        }
    }

    private var showsSend: Bool {
        ![.denied, .unsupported, .done].contains(model.phase)
    }

    /// Red dot and elapsed time while recording; the time stops when recording does.
    private var statusRow: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 5) {
                Spacer()
                if model.phase == .recording {
                    Circle().fill(WatchTheme.danger).frame(width: 7, height: 7)
                }
                Text(elapsed(now: context.date))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(WatchTheme.textMuted)
            }
        }
    }

    private func elapsed(now: Date) -> String {
        guard let started = model.started else { return "0:00" }
        let s = max(0, Int((model.stoppedAt ?? now).timeIntervalSince(started)))
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .denied:
            message("Allow the microphone for MClaude in Settings.")
            closeButton
        case .unsupported:
            message("This Mac can't transcribe. Use Compose.")
            closeButton
        default:
            if model.transcript.isEmpty {
                Text("Listening…").font(.body).foregroundStyle(WatchTheme.textMuted)
            } else {
                Text(model.transcript)
                    .font(.body)
                    .foregroundStyle(WatchTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.unreachable, model.phase == .recording {
                Text("iPhone not reachable · still recording").font(.caption2).foregroundStyle(WatchTheme.textMuted)
            }
            if model.phase == .failed {
                Text("Couldn't send. Try again.").font(.caption2).foregroundStyle(WatchTheme.danger)
            }
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(WatchTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var closeButton: some View {
        Button("Close") { model.cancel(); dismiss() }
            .buttonBorderShape(.capsule)
    }

    private func send() {
        Task {
            if await model.send() {
                if let result = model.result, result.status != "empty" { onSent(result.text, result.status) }
                dismiss()
            } else {
                onFailed(model.transcript)
            }
        }
    }
}
