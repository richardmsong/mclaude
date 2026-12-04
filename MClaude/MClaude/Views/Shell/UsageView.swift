import Charts
import SwiftUI

/// Usage page (docs/design-claude-uplift.md → Usage page): tokens and estimated list-price cost for
/// all Claude Code use on the laptop, in windows (today, last 7 days, last 30 days, lifetime).
struct UsageView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    enum Window: String, CaseIterable, Identifiable {
        case today = "Today", last7 = "7 days", last30 = "30 days", lifetime = "Lifetime"
        var id: String { rawValue }
        /// The totals card's title.
        var title: String {
            switch self { case .last7: "Last 7 days"; case .last30: "Last 30 days"; default: rawValue }
        }
    }

    /// Bar size of the chart: days for this week / this month; Lifetime picks from its span.
    enum Bucket {
        case day, week, month
        var title: String {
            switch self { case .day: "By day"; case .week: "By week"; case .month: "By month" }
        }
        var component: Calendar.Component {
            switch self { case .day: .day; case .week: .weekOfYear; case .month: .month }
        }
    }

    private enum LoadState: Equatable { case loading, loaded, failed(String) }

    @State private var window: Window = .today
    @State private var summary: UsageSummary?
    @State private var planLimits: PlanLimits?
    @State private var loadState: LoadState = .loading
    @State private var selectedDay: Date?
    @State private var showAllProjects = false

    private var calendar: Calendar { Calendar.current }

    private static func dayFormatter(_ cal: Calendar) -> DateFormatter {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    /// The first day with any recorded usage.
    private var firstUsageDay: Date? {
        summary?.days.first.flatMap { Self.dayFormatter(calendar).date(from: $0.date) }
    }

    /// First day of the window, in the phone's calendar.
    private func start(of window: Window, now: Date = Date()) -> Date {
        switch window {
        case .today: return calendar.startOfDay(for: now)
        case .last7: return calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)) ?? calendar.startOfDay(for: now)
        case .last30: return calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now)) ?? calendar.startOfDay(for: now)
        case .lifetime: return firstUsageDay ?? calendar.startOfDay(for: now)
        }
    }

    private var bucket: Bucket {
        guard window == .lifetime else { return .day }
        let today = calendar.startOfDay(for: Date())
        let span = (calendar.dateComponents([.day], from: start(of: .lifetime), to: today).day ?? 0) + 1
        return span <= 62 ? .day : span <= 182 ? .week : .month
    }

    /// Start of the bucket (day, calendar week or month) holding `date`.
    private func bucketStart(_ date: Date, _ bucket: Bucket) -> Date {
        switch bucket {
        case .day: return calendar.startOfDay(for: date)
        case .week: return calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? calendar.startOfDay(for: date)
        case .month: return calendar.dateInterval(of: .month, for: date)?.start ?? calendar.startOfDay(for: date)
        }
    }

    private var windowDays: [UsageDay] {
        guard let summary else { return [] }
        let first = Self.dayFormatter(calendar).string(from: start(of: window))
        return summary.days.filter { $0.date >= first }   // yyyy-MM-dd sorts as text
    }

    private var totals: UsageTotals { windowDays.map(\.total).reduce(UsageTotals(), +) }

    private func merged(_ key: KeyPath<UsageDay, [String: UsageTotals]>) -> [(name: String, usage: UsageTotals)] {
        var out: [String: UsageTotals] = [:]
        for day in windowDays { for (k, v) in day[keyPath: key] { out[k] = (out[k] ?? UsageTotals()) + v } }
        return out.map { ($0.key, $0.value) }
            .sorted { ($0.usage.costUSD, $0.usage.totalTokens, $1.name) > ($1.usage.costUSD, $1.usage.totalTokens, $0.name) }
    }

    /// One bar per bucket of the window through today (empty buckets included).
    private func chartBuckets(_ bucket: Bucket) -> [(date: Date, usage: UsageTotals)] {
        let f = Self.dayFormatter(calendar)
        var sums: [Date: UsageTotals] = [:]
        for day in windowDays {
            guard let d = f.date(from: day.date) else { continue }
            let key = bucketStart(d, bucket)
            sums[key] = (sums[key] ?? UsageTotals()) + day.total
        }
        var out: [(Date, UsageTotals)] = []
        var cur = bucketStart(start(of: window), bucket)
        let last = bucketStart(Date(), bucket)
        while cur <= last {
            out.append((cur, sums[cur] ?? UsageTotals()))
            guard let next = calendar.date(byAdding: bucket.component, value: 1, to: cur) else { break }
            cur = next
        }
        return out
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let planLimits, showsPlanLimits(planLimits) { planLimitsCard(planLimits) }
                    Picker("Period", selection: $window) {
                        ForEach(Window.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: window) { _, _ in selectedDay = nil; showAllProjects = false }

                    content
                }
                .padding(16)
            }
            .refreshable { await load() }
            .background(Theme.bgPage)
            .navigationTitle("Usage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .tint(Theme.clay)
        .presentationDetents([.large])
        .presentationBackground(Theme.bgPage)
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        switch loadState {
        case .loading where summary == nil:
            ProgressView("Loading usage…")
                .tint(Theme.textMuted)
                .foregroundStyle(Theme.textMuted)
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
        case .failed(let message) where summary == nil:
            VStack(spacing: 10) {
                Text("Couldn't load usage")
                    .font(.system(size: 20, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
                Text(message)
                    .font(.claudeCaption)
                    .foregroundStyle(Theme.textMuted)
                    .multilineTextAlignment(.center)
                Button("Retry") { Task { await load() } }
                    .font(.claudeUISemibold)
                    .foregroundStyle(Theme.clay)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
        default:
            if windowDays.isEmpty {
                Text("No usage in this period")
                    .font(.system(size: 20, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
            } else {
                totalsCard
                if window != .today { chartCard }
                listCard("By model", rows: merged(\.byModel), mono: true, limit: nil)
                listCard("By project", rows: merged(\.byProject), mono: false, limit: showAllProjects ? nil : 8)
            }
            footnote
        }
    }

    // MARK: Cards

    private var totalsCard: some View {
        let t = totals
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                cardTitle(window.title)
                Spacer()
                if window == .lifetime, let first = firstUsageDay {
                    Text("Since \(first.formatted(.dateTime.month(.abbreviated).day().year()))")
                        .font(.claudeFootnote)
                        .foregroundStyle(Theme.textMuted)
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(SessionInfoView.tokens(t.totalTokens))
                    .font(.system(size: 30, weight: .regular, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
                Text("tokens")
                    .font(.claudeCaption)
                    .foregroundStyle(Theme.textMuted)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(SessionInfoView.cost(t.costUSD))
                        .font(.system(size: 22, weight: .regular, design: .serif))
                        .foregroundStyle(Theme.textPrimary)
                    Text("list price")
                        .font(.claudeFootnote)
                        .foregroundStyle(Theme.textMuted)
                }
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                tile("Input", t.inputTokens)
                tile("Output", t.outputTokens)
                tile("Cache write", t.cacheWriteTokens)
                tile("Cache read", t.cacheReadTokens)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .claudeCard()
    }

    private func bucketLabel(_ date: Date, _ bucket: Bucket) -> String {
        switch bucket {
        case .day: return date.formatted(.dateTime.month(.abbreviated).day())
        case .week: return "Week of \(date.formatted(.dateTime.month(.abbreviated).day()))"
        case .month: return date.formatted(.dateTime.month(.abbreviated).year())
        }
    }

    /// Axis labels: every bar while few, then a stride that keeps them legible.
    private func axisStride(_ count: Int, _ bucket: Bucket) -> Int {
        switch bucket {
        case .day: return count <= 10 ? 1 : count <= 31 ? 5 : 10
        case .week: return count <= 6 ? 1 : count <= 13 ? 2 : 4
        case .month: return count <= 6 ? 1 : count <= 12 ? 2 : count <= 24 ? 3 : 6
        }
    }

    private func axisFormat(_ bucket: Bucket, crossesYear: Bool) -> Date.FormatStyle {
        switch bucket {
        case .day: return window == .last7 ? .dateTime.weekday(.narrow) : .dateTime.day()
        case .week: return .dateTime.month(.abbreviated).day()
        case .month: return crossesYear ? .dateTime.month(.abbreviated).year(.twoDigits) : .dateTime.month(.abbreviated)
        }
    }

    private var chartCard: some View {
        let bucket = self.bucket
        let days = chartBuckets(bucket)
        let selected = selectedDay.flatMap { sel in
            let key = bucketStart(sel, bucket)
            return days.first { $0.date == key }
        }
        let crossesYear = days.first.map { calendar.component(.year, from: $0.date) }
            != days.last.map { calendar.component(.year, from: $0.date) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                cardTitle(bucket.title)
                Spacer()
                if let selected {
                    Text("\(bucketLabel(selected.date, bucket)): \(SessionInfoView.cost(selected.usage.costUSD)) · \(SessionInfoView.tokens(selected.usage.totalTokens)) tokens")
                        .font(.claudeFootnote)
                        .monospacedDigit()
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            Chart(days, id: \.date) { day in
                BarMark(x: .value("Day", day.date, unit: bucket.component), y: .value("Cost", day.usage.costUSD))
                    .foregroundStyle(selected == nil || day.date == selected!.date
                                     ? Theme.clay : Theme.clay.opacity(0.35))
                    .cornerRadius(3)
            }
            .chartXSelection(value: $selectedDay)
            .chartXAxis {
                AxisMarks(values: .stride(by: bucket.component, count: axisStride(days.count, bucket))) { _ in
                    AxisValueLabel(format: axisFormat(bucket, crossesYear: crossesYear), centered: true)
                        .foregroundStyle(Theme.textMuted)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine().foregroundStyle(Theme.border)
                    AxisValueLabel {
                        if let v = value.as(Double.self) { Text(v >= 1 ? String(format: "$%.0f", v) : String(format: "$%.2f", v)) }
                    }
                    .foregroundStyle(Theme.textMuted)
                }
            }
            .frame(height: 150)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .claudeCard()
    }

    // MARK: Plan limits

    /// Shown when the server has limits, or to explain that the sign-in token needs refreshing.
    private func showsPlanLimits(_ p: PlanLimits) -> Bool {
        p.available || p.reason == "token_expired"
    }

    private func planLimitsCard(_ p: PlanLimits) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                cardTitle(p.plan.map { "Plan limits · \($0.capitalized)" } ?? "Plan limits")
                Spacer()
                if let at = p.fetchedAt {
                    Text("As of \(at.formatted(.dateTime.hour().minute()))")
                        .font(.claudeFootnote)
                        .foregroundStyle(Theme.textMuted)
                }
            }
            if !p.available {
                Text("Limits will show again once Claude Code refreshes its sign-in (the next time a session runs).")
                    .font(.claudeFootnote)
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(p.limits ?? []) { limit in limitRow(limit) }
            if let extra = p.extraUsage, extra.enabled {
                Text("Extra usage: \(money(extra.used, extra.currency)) of \(extra.limit.map { money($0, extra.currency) } ?? "no limit")")
                    .font(.claudeFootnote)
                    .foregroundStyle(Theme.textMuted)
            }
            if p.available, p.backend == "bedrock" {
                Text("Claude runs on Bedrock now, so these limits aren't being used.")
                    .font(.claudeFootnote)
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .claudeCard()
    }

    private func limitRow(_ limit: PlanLimits.Limit) -> some View {
        let fraction = min(max(limit.percent / 100, 0), 1)
        let color = limit.percent >= 100 ? Theme.danger : limit.percent >= 80 ? Theme.warning : Theme.clay
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(limit.label)
                    .font(.claudeCaption)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Text("\(Int(limit.percent.rounded()))%")
                    .font(.claudeCaptionSemibold)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.bgSunken)
                    Capsule().fill(color).frame(width: geo.size.width * fraction)
                }
            }
            .frame(height: 6)
            if let resets = limit.resetsAt {
                Text("Resets \(resetLabel(resets))")
                    .font(.claudeFootnote)
                    .foregroundStyle(Theme.textMuted)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(limit.label) limit, \(Int(limit.percent.rounded())) percent used"
                            + (limit.resetsAt.map { ", resets \(resetLabel($0))" } ?? ""))
    }

    /// "6:29 AM" later today, "Tue 11:59 PM" within 6 days, otherwise "Dec 9".
    private func resetLabel(_ date: Date, now: Date = Date()) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(.dateTime.hour().minute()) }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        if days >= 0, days <= 6 { return date.formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    private func money(_ amount: Double, _ currency: String?) -> String {
        guard let currency else { return String(format: "%.2f", amount) }
        return amount.formatted(.currency(code: currency))
    }

    private func listCard(_ title: String, rows: [(name: String, usage: UsageTotals)], mono: Bool, limit: Int?) -> some View {
        let shown = limit.map { Array(rows.prefix($0)) } ?? rows
        return VStack(alignment: .leading, spacing: 10) {
            cardTitle(title)
            ForEach(shown, id: \.name) { row in
                HStack {
                    Text(mono ? SessionInfoView.shortModel(row.name) : row.name)
                        .font(mono ? .claudeMono(12) : .claudeCaption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    Text(SessionInfoView.tokens(row.usage.totalTokens))
                        .font(.claudeCaption)
                        .monospacedDigit()
                        .foregroundStyle(Theme.textPrimary)
                    Text(SessionInfoView.cost(row.usage.costUSD))
                        .font(.claudeCaption)
                        .monospacedDigit()
                        .foregroundStyle(Theme.textMuted)
                        .frame(minWidth: 56, alignment: .trailing)
                }
            }
            if let limit, rows.count > limit {
                Button("\(rows.count - limit) more") { withAnimation(.snappy) { showAllProjects = true } }
                    .font(.claudeCaption)
                    .foregroundStyle(Theme.clay)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .claudeCard()
    }

    private var footnote: some View {
        var text = "All Claude Code use on this laptop, including terminal sessions. Cost is estimated from tokens at each provider's list price (Bedrock or Anthropic)."
        if let unpriced = summary?.unpricedModels, !unpriced.isEmpty {
            text += " Some models have no price: \(unpriced.map(SessionInfoView.shortModel).joined(separator: ", "))."
        }
        return Text(text)
            .font(.claudeFootnote)
            .foregroundStyle(Theme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    private func tile(_ label: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(SessionInfoView.tokens(value))
                .font(.system(size: 18, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.textPrimary)
            Text(label)
                .font(.claudeFootnote)
                .foregroundStyle(Theme.textMuted)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bgSunken, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
    }

    private func cardTitle(_ title: String) -> some View {
        Text(title)
            .font(.claudeCaptionSemibold)
            .foregroundStyle(Theme.textMuted)
    }

    // MARK: Loading

    private func load() async {
        async let limits: Void = loadPlanLimits()
        if summary == nil { loadState = .loading }
        do {
            // Every recorded day: each window, Lifetime included, is filtered from this one response
            summary = try await appState.client.fetchUsageSummary(from: "all", timeZone: calendar.timeZone)
            loadState = .loaded
        } catch {
            if case APIError.http(404) = error {
                loadState = .failed("This server doesn't support the usage page yet.")
            } else {
                loadState = .failed(error.localizedDescription)
            }
        }
        await limits
    }

    /// Independent of the usage cards: a failure (e.g. an older server) just hides the card.
    private func loadPlanLimits() async {
        planLimits = try? await appState.client.fetchPlanLimits()
    }
}
