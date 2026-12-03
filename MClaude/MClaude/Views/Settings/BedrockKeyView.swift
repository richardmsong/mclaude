import SwiftUI

// Claude backend and Bedrock key (docs/plan-bedrock-key.md → iOS app): Settings row value, the
// Claude backend screen, and the texts the drawer warning row and transcript card share.

enum BedrockKeyText {
    static let ownerOnly = "Only the laptop owner can change the Claude backend."
    /// `PUT /claude/backend` is 404 on a server from before the backend switch.
    static let switchUnavailable = "This server can't switch the backend yet. Update mclaude-server on the Mac."
    /// The server's `consoleUrl` for us-east-1, for when the state couldn't be fetched.
    static let defaultConsoleUrl =
        "https://us-east-1.console.aws.amazon.com/bedrock/home?region=us-east-1#/api-keys?tab=short-term"

    /// `8 h 12 m left`, or `42 m left` under an hour.
    static func timeLeft(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int(seconds / 60))
        let h = minutes / 60, m = minutes % 60
        return h > 0 ? "\(h) h \(m) m left" : "\(m) m left"
    }

    /// The Settings row's trailing value after `Bedrock · ` (nil on the subscription), and its colour.
    static func settingsValue(_ key: BedrockKeyStatus, now: Date) -> (text: String, color: Color)? {
        guard key.backend == .bedrock else { return nil }
        switch key.state(at: now) {
        case .ok:
            let left = key.timeLeft(at: now) ?? 0
            return (timeLeft(left), left < 3600 ? Theme.warning : Theme.textMuted)
        case .expired: return ("Expired", Theme.danger)
        case .missing: return ("Not set", Theme.textMuted)
        case .unrecognized: return ("Unknown expiry", Theme.textMuted)
        }
    }

    /// The screen's Status row: text and dot colour.
    static func status(_ key: BedrockKeyStatus, now: Date) -> (text: String, dot: Color) {
        switch key.state(at: now) {
        case .ok:
            let left = key.timeLeft(at: now) ?? 0
            return (timeLeft(left), left < 3600 ? Theme.warning : Theme.success)
        case .expired: return ("Expired", Theme.danger)
        case .missing: return ("Not set", Theme.textMuted)
        case .unrecognized: return ("Installed, expiry unknown", Theme.textMuted)
        }
    }

    /// The drawer warning, on Bedrock only: expired, or `ok` with under an hour left. Nil otherwise.
    static func drawerWarning(_ key: BedrockKeyStatus, now: Date) -> (text: String, color: Color)? {
        guard key.backend == .bedrock else { return nil }
        switch key.state(at: now) {
        case .expired: return ("Bedrock key expired", Theme.danger)
        case .ok:
            guard let left = key.timeLeft(at: now), left < 3600 else { return nil }
            return ("Bedrock key: \(timeLeft(left))", Theme.warning)
        case .missing, .unrecognized: return nil
        }
    }

    /// "Today 3:15 PM", "Yesterday 9:02 PM", "Tomorrow 1:00 AM", or "Nov 26 3:15 PM", in the phone's
    /// time zone. Lowercase day word inside a sentence.
    static func relative(_ date: Date, sentence: Bool = false) -> String {
        let calendar = Calendar.current
        let day: String
        if calendar.isDateInToday(date) { day = "Today" }
        else if calendar.isDateInYesterday(date) { day = "Yesterday" }
        else if calendar.isDateInTomorrow(date) { day = "Tomorrow" }
        else { return date.formatted(.dateTime.month(.abbreviated).day().hour().minute()) }
        let time = date.formatted(date: .omitted, time: .shortened)
        return "\(sentence ? day.lowercased() : day) \(time)"
    }

    /// The Backend section's line: `New turns in every session use Bedrock, including terminal sessions on the Mac.`
    static func backendLine(_ backend: BedrockKeyStatus.Backend) -> String {
        let name = backend == .bedrock ? "Bedrock" : "the subscription"
        return "New turns in every session use \(name), including terminal sessions on the Mac."
    }

    /// ` Continuing 3 sessions.` after a switch, or nil when none were continued.
    static func continuing(_ key: BedrockKeyStatus) -> String? {
        let continued = key.continued?.count ?? 0
        return continued > 0 ? " Continuing \(McpText.sessions(continued))." : nil
    }

    /// `Installed. Expires today 3:15 PM. Switched to Bedrock. Continuing 3 sessions.`
    static func installed(_ key: BedrockKeyStatus) -> String {
        var line = "Installed."
        if let expiresAt = key.expiresAt { line += " Expires \(relative(expiresAt, sentence: true))." }
        if key.switched == true { line += " Switched to Bedrock." }
        let continued = key.continued?.count ?? 0
        if continued > 0 { line += " Continuing \(McpText.sessions(continued))." }
        return line
    }
}

/// Settings → Claude backend: the backend picker, the current key's state, and pasting a new one.
struct BedrockKeyView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase
    @State private var key = ""
    @FocusState private var keyFocused: Bool
    @State private var installing = false
    @State private var installError: String?
    @State private var installedLine: String?
    /// The backend a `PUT /claude/backend` in flight asks for; the picker shows it meanwhile.
    @State private var switchingTo: BedrockKeyStatus.Backend?
    @State private var switchError: String?
    /// ` Continuing 3 sessions.` after a switch, until the screen next refreshes.
    @State private var switchContinued: String?

    private var canInstall: Bool { !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !installing }

    var body: some View {
        Form {
            if appState.bedrockKeyForbidden {
                Section {
                    Text(BedrockKeyText.ownerOnly)
                        .foregroundStyle(Theme.textSecondary)
                }
                .listRowBackground(Theme.bgRaised)
            } else {
                if let status = appState.bedrockKey { backendSection(status) }
                currentKeySection
                newKeySection
            }
        }
        .font(.claudeUI)
        .foregroundStyle(Theme.textPrimary)
        .scrollContentBackground(.hidden)
        .background(Theme.bgPage)
        .navigationTitle("Claude backend")
        .navigationBarTitleDisplayMode(.inline)
        // On appear; returning to the foreground refreshes it app-wide (MClaudeApp), which this reads.
        .task { await appState.refreshBedrockKey() }
        .onChange(of: scenePhase) { _, phase in
            // The screen refreshes: the switch's "Continuing N sessions." goes
            if phase == .active { switchContinued = nil }
        }
    }

    // MARK: Backend

    private func backendSection(_ status: BedrockKeyStatus) -> some View {
        let selection = Binding<BedrockKeyStatus.Backend>(
            get: { switchingTo ?? status.backend },
            set: { switchBackend(to: $0) })
        return Section {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Backend", selection: selection) {
                    Text("Subscription").tag(BedrockKeyStatus.Backend.subscription)
                    Text("Bedrock").tag(BedrockKeyStatus.Backend.bedrock)
                }
                .pickerStyle(.segmented)
                .disabled(switchingTo != nil || installing)

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    (Text(BedrockKeyText.backendLine(status.backend))
                        .foregroundStyle(Theme.textSecondary)
                     + Text(switchContinued ?? "")
                        .foregroundStyle(Theme.success))
                        .font(.claudeCaption)
                        .fixedSize(horizontal: false, vertical: true)
                    if switchingTo != nil {
                        Spacer(minLength: 0)
                        ProgressView().controlSize(.small)
                    }
                }

                if let switchError {
                    Text(switchError)
                        .font(.claudeCaption)
                        .foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
        } header: {
            sectionHeader("Backend")
        }
        .listRowBackground(Theme.bgRaised)
    }

    /// Tapping the other segment: `PUT /claude/backend` right away, no confirmation. On failure the
    /// picker snaps back to the current backend and the server's text shows below the line.
    private func switchBackend(to backend: BedrockKeyStatus.Backend) {
        guard switchingTo == nil, !installing, let current = appState.bedrockKey?.backend, backend != current else { return }
        switchingTo = backend
        switchError = nil
        switchContinued = nil
        Task {
            do {
                let status = try await appState.client.setClaudeBackend(backend)
                appState.bedrockKeyInstalled(status)
                switchContinued = BedrockKeyText.continuing(status)
            } catch {
                switch McpText.status(of: error) {
                case 403: switchError = BedrockKeyText.ownerOnly
                case 404: switchError = BedrockKeyText.switchUnavailable
                default: switchError = McpText.message(for: error)
                }
                // No key, or an expired one: paste a new key below
                if backend == .bedrock, McpText.status(of: error) == 409 { keyFocused = true }
            }
            switchingTo = nil
        }
    }

    // MARK: Current key

    private var currentKeySection: some View {
        Section {
            if let status = appState.bedrockKey {
                // Counts down live while the screen is open
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let s = BedrockKeyText.status(status, now: context.date)
                    HStack {
                        Text("Status")
                        Spacer()
                        Circle().fill(s.dot).frame(width: 8, height: 8)
                        Text(s.text)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Status: \(s.text)")
                }
                if status.state == .ok || status.state == .expired {
                    if let expiresAt = status.expiresAt { valueRow("Expires", BedrockKeyText.relative(expiresAt)) }
                    if let issuedAt = status.issuedAt { valueRow("Issued", BedrockKeyText.relative(issuedAt)) }
                }
            } else if let error = appState.bedrockKeyError {
                Text(error)
                    .font(.claudeCaption)
                    .foregroundStyle(Theme.danger)
            } else {
                HStack {
                    Text("Status")
                    Spacer()
                    ProgressView()
                }
            }
        } header: {
            sectionHeader("Current key")
        }
        .listRowBackground(Theme.bgRaised)
    }

    private func valueRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(Theme.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: New key

    private var newKeySection: some View {
        Section {
            // The real browser: the AWS passkey sign-in doesn't work in an in-app web view
            Button {
                let string = appState.bedrockKey?.consoleUrl ?? BedrockKeyText.defaultConsoleUrl
                if let url = URL(string: string) { UIApplication.shared.open(url) }
            } label: {
                HStack {
                    Text("Open AWS console")
                        .foregroundStyle(Theme.clay)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textMuted)
                }
            }
            .disabled(installing)
            .accessibilityHint("Opens the Bedrock API keys page in your browser")

            SecureField("Paste the key (bedrock-api-key-…)", text: $key)
                .focused($keyFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .disabled(installing)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    // The system paste button: no clipboard permission prompt
                    PasteButton(payloadType: String.self) { strings in
                        guard let text = strings.first else { return }
                        DispatchQueue.main.async {
                            key = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            installError = nil
                        }
                    }
                    .buttonBorderShape(.capsule)
                    .labelStyle(.titleAndIcon)
                    .tint(Theme.link)
                    .disabled(installing)

                    Spacer()

                    Button(action: install) {
                        HStack(spacing: 8) {
                            if installing {
                                ProgressView().controlSize(.small).tint(.white)
                            }
                            Text(installing ? "Checking…" : "Install")
                        }
                    }
                    .buttonStyle(ClayCapsuleButtonStyle(enabled: canInstall || installing))
                    .disabled(!canInstall)
                }

                if let installError {
                    Text(installError)
                        .font(.claudeCaption)
                        .foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let installedLine {
                    Text(installedLine)
                        .font(.claudeCaption)
                        .foregroundStyle(Theme.success)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
        } header: {
            sectionHeader("New key")
        } footer: {
            Text("In the console: API keys → Short-term API keys → Generate. Copy the key, then come back and paste it here.")
                .font(.claudeFootnote)
                .foregroundStyle(Theme.textMuted)
        }
        .listRowBackground(Theme.bgRaised)
    }

    /// Check and install the pasted key. Kept in the field on failure so it can be fixed or retried.
    private func install() {
        let text = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !installing else { return }
        installing = true
        installError = nil
        installedLine = nil
        keyFocused = false
        Task {
            do {
                let status = try await appState.client.installBedrockKey(text)
                appState.bedrockKeyInstalled(status)
                key = ""
                installedLine = BedrockKeyText.installed(status)
                // The backend is now Bedrock: a failed switch's message no longer applies
                switchError = nil
            } catch {
                installError = McpText.status(of: error) == 403 ? BedrockKeyText.ownerOnly : McpText.message(for: error)
            }
            installing = false
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.claudeCaptionSemibold)
            .foregroundStyle(Theme.textMuted)
    }
}
