import SwiftUI
import UIKit

/// Images on the watch: prompt thumbnails, tool-result images and the full-screen viewer
/// (docs/plan-watch-app.md → Images). Each loads through the iPhone (`image` request) when shown.
struct ImageTile: View {
    enum Style { case thumbnail, wide }

    let path: String
    let style: Style
    @Environment(WatchStore.self) private var store
    @State private var image: UIImage?
    @State private var failed = false

    /// A video's poster: shown with a play badge.
    private var isPoster: Bool { path.hasSuffix("-poster.jpg") }

    var body: some View {
        Group {
            if let image = image ?? store.cachedImage(path) {
                NavigationLink(value: WatchRoute.image(path)) { picture(image) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isPoster ? "Video" : "Image")
                    .accessibilityHint("Shows it full screen")
            } else if failed {
                Button { Task { await load() } } label: {
                    placeholder(Image(systemName: "photo").font(.footnote).foregroundStyle(WatchTheme.textMuted))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Image didn't load")
                .accessibilityHint("Tries again")
            } else {
                placeholder(ProgressView().controlSize(.mini))
            }
        }
        .task(id: path) { if store.cachedImage(path) == nil { await load() } }
    }

    private func load() async {
        failed = false
        if let loaded = await store.image(path) { image = loaded } else { failed = true }
    }

    @ViewBuilder private func picture(_ image: UIImage) -> some View {
        switch style {
        case .thumbnail:
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: 44, height: 44)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .bottomTrailing) {
                    if isPoster {
                        Image(systemName: "play.fill").font(.system(size: 9)).foregroundStyle(.white)
                            .padding(3).background(.black.opacity(0.55), in: Circle()).padding(2)
                    }
                }
        case .wide:
            Image(uiImage: image).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: .infinity, maxHeight: 140, alignment: .leading)
        }
    }

    private func placeholder(_ content: some View) -> some View {
        RoundedRectangle(cornerRadius: 8).fill(WatchTheme.raised)
            .frame(width: style == .thumbnail ? 44 : nil, height: style == .thumbnail ? 44 : 80)
            .frame(maxWidth: style == .wide ? .infinity : nil)
            .overlay { content }
    }
}

/// A prompt's attached images: 44pt thumbnails, right-aligned, three to a row.
struct PromptImages: View {
    let paths: [String]

    var body: some View {
        // By position: the same photo can be attached twice.
        let rows = stride(from: 0, to: paths.count, by: 3).map { Array(paths[$0..<min($0 + 3, paths.count)]) }
        VStack(alignment: .trailing, spacing: 4) {
            ForEach(rows.indices, id: \.self) { r in
                HStack(spacing: 4) {
                    ForEach(rows[r].indices, id: \.self) { ImageTile(path: rows[r][$0], style: .thumbnail) }
                }
            }
        }
    }
}

/// One image on black, fitted to the screen; the Digital Crown zooms 1×–4×, dragging pans
/// while zoomed, a double tap goes back to 1×.
struct ImageViewerView: View {
    let path: String
    @Environment(WatchStore.self) private var store
    @State private var image: UIImage?
    @State private var failed = false
    @State private var zoom = 1.0
    @State private var offset = CGSize.zero
    @State private var dragStart = CGSize.zero
    @FocusState private var crownFocused: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let image {
                    let fitted = Self.fit(image.size, in: geo.size)
                    Image(uiImage: image).resizable()
                        .frame(width: fitted.width, height: fitted.height)
                        .scaleEffect(zoom)
                        .offset(offset)
                        .accessibilityLabel("Image")
                } else if failed {
                    Button("Retry") { Task { await load() } }
                } else {
                    ProgressView()
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture().onChanged { v in
                offset = clamp(CGSize(width: dragStart.width + v.translation.width,
                                      height: dragStart.height + v.translation.height), geo.size)
            }.onEnded { _ in dragStart = offset }, including: zoom > 1.01 ? .all : .subviews)
            .onTapGesture(count: 2) {
                withAnimation(.easeOut(duration: 0.2)) { zoom = 1; offset = .zero; dragStart = .zero }
            }
            .onChange(of: zoom) { _, _ in
                offset = clamp(offset, geo.size)
                dragStart = offset
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .crownZoom($zoom, focused: $crownFocused)
        .onAppear { crownFocused = true }
        .task { await load() }
    }

    private func load() async {
        failed = false
        if let loaded = await store.image(path) { image = loaded } else { failed = true }
    }

    /// The image's size fitted inside `bounds`.
    static func fit(_ size: CGSize, in bounds: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return bounds }
        let k = min(bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: size.width * k, height: size.height * k)
    }

    /// Keeps the zoomed image covering the screen where it's bigger than it.
    private func clamp(_ o: CGSize, _ bounds: CGSize) -> CGSize {
        guard let image else { return .zero }
        let fitted = Self.fit(image.size, in: bounds)
        let maxX = max(0, (fitted.width * zoom - bounds.width) / 2)
        let maxY = max(0, (fitted.height * zoom - bounds.height) / 2)
        return CGSize(width: min(maxX, max(-maxX, o.width)), height: min(maxY, max(-maxY, o.height)))
    }
}

private extension View {
    /// The Digital Crown drives `zoom` from 1× to 4× (watchOS only; the iPhone build skips it).
    @ViewBuilder func crownZoom(_ zoom: Binding<Double>, focused: FocusState<Bool>.Binding) -> some View {
        #if os(watchOS)
        focusable()
            .focused(focused)
            .digitalCrownRotation(zoom, from: 1, through: 4, by: 0.05, sensitivity: .low,
                                  isContinuous: false, isHapticFeedbackEnabled: true)
        #else
        self
        #endif
    }
}
