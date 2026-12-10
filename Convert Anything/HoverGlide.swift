import SwiftUI

// The highlight under the pointer. Within a group (the footer, the Recent list, a row's icons) there's one
// highlight, and it glides from item to item instead of blinking off and on; it fades in and out at the
// group's ends. With Reduce Motion on, it fades from one item to the next instead.
//
// The group watches the pointer itself and hit-tests the items' frames, each reaching a little into the gap
// beside it, so crossing a gap between two buttons doesn't count as leaving. Nothing runs between pointer
// moves: no timers, and items redraw only when their own state changes.

extension View {
    /// Makes this view a group whose items share one gliding highlight. `reach` is how far into a gap an item's
    /// hover area extends: about half the gap between items.
    func hoverGlideGroup(reach: CGFloat = 3) -> some View {
        modifier(HoverGlideGroup(reach: reach))
    }

    /// An item of the enclosing `hoverGlideGroup`. Outside a group it draws its own highlight while
    /// `fallback` is true, the way rows did before groups.
    /// `pressed` shows the highlight whatever the pointer tracking says: a click straight after the menu opens
    /// can come before the first hover, and the button should still light up under it.
    func hoverGlide(_ fallback: Bool = false, pressed: Bool = false, enabled: Bool = true, cornerRadius: CGFloat = 6) -> some View {
        modifier(HoverGlideItem(fallback: fallback, pressed: pressed, enabled: enabled, cornerRadius: cornerRadius))
    }

    /// The rounded highlight behind a row under the pointer, for a view that isn't in a group.
    func hoverHighlight(_ on: Bool, cornerRadius: CGFloat = 6) -> some View {
        background(.quaternary.opacity(on ? 1 : 0), in: RoundedRectangle(cornerRadius: cornerRadius))
    }
}

/// A borderless text button that highlights like the panel's other buttons and dims while pressed.
struct GlideButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Glide(configuration: configuration) }

    private struct Glide: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.4)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
                .hoverGlide(hovering, pressed: configuration.isPressed, enabled: isEnabled, cornerRadius: 5)
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == GlideButtonStyle {
    static var glide: GlideButtonStyle { GlideButtonStyle() }
}

// MARK: - How it works

@Observable private final class HoverGlide {
    struct Highlight: Identifiable, Equatable {
        let id: UUID
        var rect: CGRect
        var cornerRadius: CGFloat
        var on: Bool
    }

    /// What's drawn: one highlight that moves, or (Reduce Motion) the one fading out and the one fading in.
    private(set) var highlights: [Highlight] = []

    @ObservationIgnored let space = UUID()
    @ObservationIgnored var reach: CGFloat = 3
    @ObservationIgnored var reduceMotion = false
    @ObservationIgnored private var items: [UUID: (rect: CGRect, cornerRadius: CGFloat, enabled: Bool)] = [:]
    @ObservationIgnored private var hovered: UUID?

    /// Speeds up and then clearly eases into place, quick enough to keep up with the pointer between rows.
    private static let glide = Animation.timingCurve(0.25, 0.1, 0.25, 1, duration: 0.22)
    private static let appear = Animation.easeOut(duration: 0.08)   // Fast, so it's there as soon as the pointer is
    private static let fade = Animation.easeOut(duration: 0.15)

    func update(_ id: UUID, rect: CGRect? = nil, cornerRadius: CGFloat, enabled: Bool) {
        let rect = rect ?? items[id]?.rect ?? .zero
        items[id] = (rect, cornerRadius, enabled)
        guard id == hovered else { return }
        if enabled { show(id) } else { pointer(at: nil) }
    }

    func remove(_ id: UUID) {
        items[id] = nil
        if id == hovered { pointer(at: nil) }
    }

    /// An item is being pressed: it's under the pointer, whatever the hover tracking has reported so far.
    func press(_ id: UUID) {
        guard id != hovered, items[id]?.enabled == true else { return }
        hovered = id
        show(id)
    }

    /// The pointer moved to `point` in the group's space, or left it (nil).
    func pointer(at point: CGPoint?) {
        var target: UUID?
        if let point {
            target = items
                .filter { $0.value.rect.insetBy(dx: -reach, dy: -reach).contains(point) }
                .min { distance($0.value.rect, point) < distance($1.value.rect, point) }
                .flatMap { $0.value.enabled ? $0.key : nil }
        }
        guard target != hovered else { return }
        hovered = target
        if let target { show(target) } else { hide() }
    }

    private func show(_ id: UUID) {
        guard let item = items[id] else { return }
        if reduceMotion {
            // The old one fades out where it is while the new one fades in.
            let highlight = Highlight(id: id, rect: item.rect, cornerRadius: item.cornerRadius, on: true)
            withAnimation(Self.fade) {
                highlights = highlights.filter { $0.id != id && $0.on }.map { var old = $0; old.on = false; return old } + [highlight]
            }
        } else if let current = highlights.last, current.on {
            // Already showing: the same highlight moves over.
            withAnimation(Self.glide) {
                highlights = [Highlight(id: current.id, rect: item.rect, cornerRadius: item.cornerRadius, on: true)]
            }
        } else {
            // From nothing: a new one fades in in place (the old one, already faded out, goes).
            withAnimation(Self.appear) {
                highlights = [Highlight(id: UUID(), rect: item.rect, cornerRadius: item.cornerRadius, on: true)]
            }
        }
    }

    private func hide() {
        withAnimation(Self.fade) {
            highlights = highlights.map { var old = $0; old.on = false; return old }
        }
    }

    private func distance(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        hypot(rect.midX - point.x, rect.midY - point.y)
    }
}

private struct HoverGlideKey: EnvironmentKey {
    static let defaultValue: HoverGlide? = nil
}

private extension EnvironmentValues {
    var hoverGlide: HoverGlide? {
        get { self[HoverGlideKey.self] }
        set { self[HoverGlideKey.self] = newValue }
    }
}

private struct HoverGlideGroup: ViewModifier {
    let reach: CGFloat
    @State private var glide = HoverGlide()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .environment(\.hoverGlide, glide)
            .contentShape(Rectangle())   // So gaps between items count as inside the group
            .onContinuousHover(coordinateSpace: .named(glide.space)) { phase in
                glide.reach = reach
                glide.reduceMotion = reduceMotion
                switch phase {
                case .active(let point): glide.pointer(at: point)
                case .ended: glide.pointer(at: nil)
                }
            }
            .background(alignment: .topLeading) { Highlights(glide: glide) }
            .coordinateSpace(.named(glide.space))
    }
}

/// Only this redraws as the pointer moves between items, not the group's content.
private struct Highlights: View {
    let glide: HoverGlide

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(glide.highlights) { highlight in
                RoundedRectangle(cornerRadius: highlight.cornerRadius)
                    .fill(.quaternary)
                    .frame(width: highlight.rect.width, height: highlight.rect.height)
                    .offset(x: highlight.rect.minX, y: highlight.rect.minY)
                    .opacity(highlight.on ? 1 : 0)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct HoverGlideItem: ViewModifier {
    let fallback: Bool
    let pressed: Bool
    let enabled: Bool
    let cornerRadius: CGFloat
    @Environment(\.hoverGlide) private var glide
    @State private var id = UUID()
    @State private var rect: CGRect?

    func body(content: Content) -> some View {
        if let glide {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(glide.space)) } action: {
                    rect = $0
                    glide.update(id, rect: $0, cornerRadius: cornerRadius, enabled: enabled)
                }
                .onChange(of: enabled) { glide.update(id, cornerRadius: cornerRadius, enabled: enabled) }
                .onChange(of: pressed) { if pressed { glide.press(id) } }
                // Closing the menu takes the item away (onDisappear) but keeps it, and reopening it doesn't report
                // the frame again because it hasn't changed, so the item comes back with the frame it had. Without
                // this, nothing in the menu lights up after it's been closed and reopened.
                .onAppear { if let rect { glide.update(id, rect: rect, cornerRadius: cornerRadius, enabled: enabled) } }
                .onDisappear { glide.remove(id) }
        } else {
            content.hoverHighlight((fallback || pressed) && enabled, cornerRadius: cornerRadius)
        }
    }
}
