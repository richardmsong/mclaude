import SwiftUI
#if os(watchOS)
import WatchKit
#endif

/// docs/plan-watch-app.md → New session: pick a recent project; the new session opens empty.
struct NewSessionView: View {
    @Environment(WatchStore.self) private var store
    /// Opens the new session's screen in place of this one.
    let onCreated: (String) -> Void

    private enum Load: Equatable { case loading, loaded([WatchStore.Project]), failed }
    @State private var load: Load = .loading
    @State private var creating: String?
    @State private var failed = false

    var body: some View {
        Group {
            switch load {
            case .loading:
                ProgressView()
            case .failed:
                VStack(spacing: 8) {
                    Text("Couldn't load projects").font(.footnote).foregroundStyle(WatchTheme.textSecondary)
                    Button("Retry") { Task { await fetch() } }
                }
            case .loaded(let projects):
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    List {
                        if failed {
                            Text("Couldn't start the session. Try again.")
                                .font(.footnote)
                                .foregroundStyle(WatchTheme.danger)
                                .listRowBackground(Color.clear)
                        }
                        if projects.isEmpty {
                            Text("No projects").foregroundStyle(WatchTheme.textMuted).listRowBackground(Color.clear)
                        }
                        ForEach(projects) { project in
                            Button { create(project) } label: { row(project, now: context.date) }
                                .disabled(creating != nil)
                        }
                    }
                }
            }
        }
        .navigationTitle("New session")
        .task { await fetch() }
    }

    private func row(_ project: WatchStore.Project, now: Date) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name)
                    .font(.headline)
                    .foregroundStyle(WatchTheme.textPrimary)
                    .lineLimit(1)
                if let used = project.lastUsed {
                    Text(WatchSession.shortAge(from: used, now: now))
                        .font(.caption2)
                        .foregroundStyle(WatchTheme.textMuted)
                }
            }
            Spacer(minLength: 0)
            if creating == project.path { ProgressView().frame(width: 16, height: 16) }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func fetch() async {
        load = .loading
        if let projects = await store.projects() { load = .loaded(projects) } else { load = .failed }
    }

    private func create(_ project: WatchStore.Project) {
        creating = project.path
        failed = false
        Task {
            let id = await store.createSession(cwd: project.path)
            creating = nil
            haptic(success: id != nil)
            if let id { onCreated(id) } else { failed = true }
        }
    }

    private func haptic(success: Bool) {
        #if os(watchOS)
        WKInterfaceDevice.current().play(success ? .success : .failure)
        #endif
    }
}
