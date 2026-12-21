import SwiftUI
import AVKit

/// Small capsule tag: REC, SAVED, SAVING 42%…
struct Badge: View {
    let text: String
    let color: Color

    init(_ text: String, _ color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(color.opacity(0.9), in: Capsule())
            .foregroundStyle(.white)
    }
}

struct RecBadge: View {
    var body: some View { Badge("REC", .red) }
}

/// A red/amber dot for the guide grid's schedule state.
struct RecordDot: View {
    let mark: AppStore.RecordMark

    var body: some View {
        switch mark {
        case .notScheduled:
            EmptyView()
        case .scheduled:
            Image(systemName: "circle.fill").foregroundStyle(.red)
        case .recordingNow:
            Image(systemName: "record.circle.fill").foregroundStyle(.red)
        case .skipped:
            Image(systemName: "circle").foregroundStyle(.orange)
        }
    }
}

/// Flat, size-preserving button style for dense grids (the system card
/// style enlarges and pads, which breaks the guide's time alignment).
struct GuideCellStyle: ButtonStyle {
    enum Kind { case program, onNow, channel }
    let kind: Kind

    func makeBody(configuration: Configuration) -> some View {
        CellBody(configuration: configuration, kind: kind)
    }

    private struct CellBody: View {
        let configuration: ButtonStyle.Configuration
        let kind: Kind
        @Environment(\.isFocused) private var focused

        private var fill: Color {
            switch kind {
            case .program: return Color.white.opacity(0.10)
            case .onNow: return Color.blue.opacity(0.35)
            case .channel: return Color.white.opacity(0.06)
            }
        }

        var body: some View {
            configuration.label
                .foregroundStyle(focused ? Color.black : Color.white)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(focused ? Color.white : fill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.white.opacity(focused ? 0 : 0.10), lineWidth: 1)
                )
                .padding(2)
                .animation(.easeOut(duration: 0.12), value: focused)
        }
    }
}

/// The toast that AppStore.showToast raises.
struct ToastView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        if let t = store.toast {
            Text(t)
                .font(.callout)
                .padding(.horizontal, 28)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 40)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Top banner when the proxy can't be reached, with a retry.
struct ErrorBanner: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        if let e = store.lastError {
            HStack(spacing: 20) {
                Image(systemName: "wifi.exclamationmark")
                Text(e).lineLimit(2)
                Button("Retry") { Task { await store.loadAll() } }
            }
            .font(.callout)
            .padding(.horizontal, 28)
            .padding(.vertical, 14)
            .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
            .padding(.top, 20)
        }
    }
}

/// List rows on tvOS rely on the system flipping a focused row's label to dark
/// text on its white focus platter. After returning from the full-screen
/// player that flip is sometimes lost and the focused row renders white on
/// white. Apply this to the row's Button / NavigationLink: it tracks that
/// control's focus itself (the isFocused environment value doesn't reach a
/// List row's label reliably on tvOS) and picks the label's color scheme from
/// it, so .primary / .secondary / .tertiary resolve correctly either way.
struct FocusContrast: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, focused ? .light : .dark)
            .focused($focused)
    }
}

extension View {
    func focusContrast() -> some View { modifier(FocusContrast()) }
}

// MARK: - Mini player

/// Shows an AVPlayer's video without controls (the mini player). The same
/// AVPlayer can be on screen here and in the full-screen player at once.
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        v.backgroundColor = .black
        return v
    }

    func updateUIView(_ v: LayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }
}

/// What's playing, as a small tile in the top-right corner beside the tab
/// bar on every browse screen: just the video, no text. Select it to go back
/// to the full player (reach it by moving right from the tab bar, or up from
/// the right side of a screen). Picking the same channel or recording again
/// also expands it; Play/Pause on the remote pauses it; leaving the app
/// stops it.
struct MiniPlayerView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        // While it's in the system PiP window, that window is the mini player.
        if let ctl = store.playback, !store.systemPipActive {
            MiniPlayerContent(ctl: ctl)
        }
    }
}

private struct MiniPlayerContent: View {
    @ObservedObject var ctl: PlaybackController
    @EnvironmentObject var store: AppStore
    static let size = CGSize(width: 192, height: 108)

    var body: some View {
        Button {
            store.playerFullScreen = true
        } label: {
            ZStack(alignment: .bottomTrailing) {
                PlayerLayerView(player: ctl.player)
                if ctl.error != nil {
                    Image(systemName: "exclamationmark.triangle").font(.title)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if ctl.status != nil {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                // The corner stream keeps playing too (and holding its tuner);
                // say so, since only the main one is shown here.
                if store.pip != nil {
                    Image(systemName: "pip.fill")
                        .font(.caption2)
                        .padding(4)
                        .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
            }
            .frame(width: MiniPlayerContent.size.width, height: MiniPlayerContent.size.height)
            .background(Color.black)
        }
        .buttonStyle(.card)
    }
}

// MARK: - Focus helpers

/// Move focus to the first of `targets` that takes it. A target can refuse
/// (disabled, scrolled away, or a control that ignores the request), so each
/// one is checked a moment later and the next tried, rather than leaving
/// focus nowhere.
@MainActor
func moveFocus<V: Hashable>(_ focus: FocusState<V?>.Binding, to targets: [V]) {
    guard let first = targets.first else { return }
    Task { @MainActor in
        focus.wrappedValue = first
        try? await Task.sleep(for: .milliseconds(60))
        if focus.wrappedValue != first { moveFocus(focus, to: Array(targets.dropFirst())) }
    }
}

/// Makes the empty part of a screen's header row (its title, the guide's
/// details line) focusable, and hands focus straight on to the header's
/// controls when it gets it. The controls sit at the right, so Down from a
/// tab bar item that isn't above one of them skipped the header and landed
/// in the list below (focusSection doesn't steer moves that start in the
/// system tab bar). It also makes Left from the first control a no-op.
struct HeaderFocusCatcher<V: Hashable>: ViewModifier {
    let focus: FocusState<V?>.Binding
    let id: V
    /// The controls to hand focus to, in order of preference.
    let targets: () -> [V]

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .focusable()
            .focused(focus, equals: id)
            .onChange(of: focus.wrappedValue) { _, f in
                if f == id { moveFocus(focus, to: targets()) }
            }
    }
}

extension View {
    func headerFocusCatcher<V: Hashable>(_ focus: FocusState<V?>.Binding, id: V,
                                         targets: @escaping () -> [V]) -> some View {
        modifier(HeaderFocusCatcher(focus: focus, id: id, targets: targets))
    }
}
