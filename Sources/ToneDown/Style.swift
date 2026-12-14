import AppKit
import SwiftUI

/// One type scale, one spacing scale and the glass shapes, shared by the
/// menu, Settings and Welcome.
enum Style {
    // MARK: Type

    /// Window and card titles: the app name in the menu, Welcome's heading.
    static let title = Font.system(size: 15, weight: .semibold)
    /// Everything else people read.
    static let body = Font.system(size: 13)
    /// Row titles and section headers.
    static let bodyEmphasis = Font.system(size: 13, weight: .semibold)
    /// Times, units, the one-line notes.
    static let secondary = Font.system(size: 11)

    // MARK: Space

    /// 4 · 8 · 12 · 16 · 24
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    /// Where a grouped Form's boxes start in a Settings window, so bars
    /// outside the Form line up with them.
    static let formInset: CGFloat = 23

    /// The width of a leading icon column, so text after it lines up.
    static let iconColumn: CGFloat = 16
    /// The square an icon-only button's symbol sits in.
    static let iconButton: CGFloat = 18
    /// The trailing column for a slider's value or button, so rows line up.
    static let valueColumn: CGFloat = 64

    // MARK: Motion

    /// Whether macOS's Reduce Motion is on. Then things fade instead of
    /// sliding, scaling or bouncing.
    @MainActor static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// The main curve, for rows, sections and cards: quick, and settles
    /// without bounce.
    @MainActor static var motion: Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : .smooth(duration: 0.28)
    }
    /// Small things: numbers, icons, hover, a button's label.
    @MainActor static var quick: Animation {
        reduceMotion ? .easeInOut(duration: 0.12) : .snappy(duration: 0.2)
    }
    /// Glass changing shape, and pages arriving: a little spring.
    @MainActor static var morph: Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.38, bounce: 0.14)
    }

    /// Cards and lines arrive by un-blurring and leave by fading.
    @MainActor static var appear: AnyTransition { AnyTransition(Arrive(scale: 0.97, blur: 6)) }
    /// Rows in a Form that come and go: drop in a little and fade.
    @MainActor static var row: AnyTransition { AnyTransition(Arrive(offset: -6)) }
    /// A new line at the top of a list, such as the latest bleep.
    @MainActor static var slideIn: AnyTransition { AnyTransition(Arrive(scale: 0.98, offset: -10, blur: 4)) }
    /// Content swapping inside glass that morphs: a blur and a fade, no
    /// movement, so the glass does the moving.
    @MainActor static var swap: AnyTransition { AnyTransition(Arrive(blur: 5)) }

    // MARK: Shapes

    /// Cards in the menu.
    static let cardRadius: CGFloat = 14
    static var card: RoundedRectangle { RoundedRectangle(cornerRadius: cardRadius, style: .continuous) }
}

extension View {
    /// A Liquid Glass panel that sizes to its content. Cards with the same
    /// `id` morph into one another inside a `GlassEffectContainer` that sets
    /// `glassNamespace`.
    func glassCard(padding: CGFloat = Style.Space.m, id: String? = nil) -> some View {
        modifier(GlassCard(padding: padding, id: id))
    }

    /// A one-line note under a control: 11 pt, secondary.
    func note() -> some View {
        self.font(Style.secondary).foregroundStyle(.secondary)
    }

    /// Grows a touch under the pointer.
    func hoverLift(_ scale: CGFloat = 1.08) -> some View {
        modifier(HoverLift(scale: scale))
    }

    /// A symbol bounces once when it first shows.
    func bounceOnAppear() -> some View {
        modifier(BounceOnAppear())
    }

    /// Fades and settles into place when shown, `order` steps after the first.
    func entrance(_ shown: Bool, order: Int = 0) -> some View {
        modifier(Entrance(shown: shown, order: order))
    }
}

extension EnvironmentValues {
    /// The namespace glass cards morph in. Set by the menu.
    @Entry var glassNamespace: Namespace.ID?
}

private struct GlassCard: ViewModifier {
    let padding: CGFloat
    let id: String?
    @Environment(\.glassNamespace) private var namespace

    func body(content: Content) -> some View {
        let card = content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: Style.card)
        if let id, let namespace {
            card
                .glassEffectID(id, in: namespace)
                .glassEffectTransition(.matchedGeometry)
        } else {
            card.glassEffectTransition(.materialize)
        }
    }
}

/// Insertion: fade in from a little smaller, higher and blurred. Removal:
/// fade out. With Reduce Motion, only the fade.
struct Arrive: Transition {
    var scale: CGFloat = 1
    var offset: CGFloat = 0
    var blur: CGFloat = 0

    func body(content: Content, phase: TransitionPhase) -> some View {
        ArriveEffect(content: content, phase: phase, scale: scale, offset: offset, blur: blur)
    }
}

private struct ArriveEffect<Content: View>: View {
    let content: Content
    let phase: TransitionPhase
    let scale: CGFloat
    let offset: CGFloat
    let blur: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let arriving = phase == .willAppear && !reduceMotion
        let leaving = phase == .didDisappear && !reduceMotion
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .scaleEffect(arriving ? scale : 1, anchor: .top)
            .offset(y: arriving ? offset : 0)
            .blur(radius: arriving ? blur : leaving ? blur / 2 : 0)
    }
}

private struct HoverLift: ViewModifier {
    let scale: CGFloat
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(hovering && isEnabled && !reduceMotion ? scale : 1)
            .animation(Style.quick, value: hovering)
            .onHover { hovering = $0 }
    }
}

private struct BounceOnAppear: ViewModifier {
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .symbolEffect(.bounce, value: shown)
            .onAppear { shown = true }
    }
}

private struct Entrance: ViewModifier {
    let shown: Bool
    let order: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 10)
            .blur(radius: shown || reduceMotion ? 0 : 4)
            .animation(Style.morph.delay(Double(order) * 0.05), value: shown)
    }
}

/// A Form row that shows or hides the rows after it, with the chevron at
/// the trailing edge. The rows it reveals are separate Form rows, so they
/// get the Form's own spacing and separators.
struct DisclosureRow: View {
    let title: String
    @Binding var isExpanded: Bool

    var body: some View {
        Button {
            withAnimation(Style.motion) { isExpanded.toggle() }
        } label: {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
    }
}

/// An ⓘ that shows the detail on hover and on click, instead of a
/// paragraph under the control.
struct InfoButton: View {
    let text: String
    @State private var shown = false

    init(_ text: String) { self.text = text }

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .symbolEffect(.bounce, value: shown)
        }
        .buttonStyle(.borderless)
        .hoverLift(1.15)
        .tint(Color.secondary)
        .help(text)
        .accessibilityLabel("More information")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            Text(text)
                .font(Style.body)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 260, alignment: .leading)
                .padding(Style.Space.m)
        }
    }
}

/// A row title with an optional one-line note under it and an optional ⓘ.
struct RowLabel: View {
    let title: String
    var note: String?
    var info: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Style.Space.xs) {
                Text(title)
                if let info { InfoButton(info) }
            }
            if let note { Text(note).note() }
        }
    }
}
