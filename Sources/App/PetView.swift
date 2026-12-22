import AppKit
import SwiftUI
import AgentPetCore

// MARK: - Animations environment key

private struct AnimationsEnabledKey: EnvironmentKey { static let defaultValue = true }
private struct PetOnScreenKey: EnvironmentKey { static let defaultValue = true }
private struct BubbleTailOffsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    var animationsEnabled: Bool {
        get { self[AnimationsEnabledKey.self] }
        set { self[AnimationsEnabledKey.self] = newValue }
    }
    /// False while the pet window can't be seen (occluded, displays asleep).
    /// Pauses non-visual timers such as the carousel rotation.
    var petOnScreen: Bool {
        get { self[PetOnScreenKey.self] }
        set { self[PetOnScreenKey.self] = newValue }
    }
    /// Horizontal shift of a pet bubble's bottom tail so it points at the pet
    /// when the pet is offset inside its window.
    var bubbleTailOffset: CGFloat {
        get { self[BubbleTailOffsetKey.self] }
        set { self[BubbleTailOffsetKey.self] = newValue }
    }
}

/// Timing for `AnimatedStatusText`'s erase/retype/ellipsis-cycle phases.
private let ERASE_INTERVAL: TimeInterval = 0.080
private let TYPE_INTERVAL: TimeInterval = 0.045
private let DOT_CYCLE_INTERVAL: TimeInterval = 0.400
/// A message that replaces one shown for less than this is swapped in
/// instantly instead of erase/retyped. Busy agents change the activity line
/// every second or two, and each typed character is a full SwiftUI re-render
/// of the bubble, so animating every change kept the app (and WindowServer)
/// busy continuously. The typewriter still plays for "calm" transitions.
private let SNAP_WINDOW: TimeInterval = 3.0
/// Elapsed-time labels show seconds below this many seconds, then whole
/// minutes. Shared by the label (`AgentRow.elapsedString`) and its tick
/// schedule (`ElapsedSchedule`) so the two can't drift apart.
private let ELAPSED_SECONDS_LIMIT = 60

/// The pet sprite alone (imported pack, reacting to mood). Shows a paw
/// placeholder if no pet is selected yet. The pet id and mood come from the
/// per-window model rather than the global `PetController`.
struct PetView: View {
    @ObservedObject var model: PetWindowModel
    var size: CGFloat = 120
    @ObservedObject private var imagePets = ImagePetStore.shared
    @ObservedObject private var bindings = PetBindingsStore.shared
    @ObservedObject private var pet = PetController.shared

    var body: some View {
        content
            .frame(width: size, height: size)
            .contentShape(Rectangle())
    }

    @ViewBuilder private var content: some View {
        if let id = model.petID, let pack = imagePets.pack(id: id) {
            let clip = bindings.clipIndex(packId: pack.id, clipCount: pack.clipCount, mood: model.mood)
            ImageSpriteView(frames: pack.clip(clip), mood: model.mood,
                            fps: pet.spriteFPS(forMood: model.mood), size: size)
        } else {
            Image(systemName: "pawprint.fill")
                .font(.system(size: size * 0.4))
                .foregroundStyle(.secondary)
        }
    }
}

/// Reports the natural size of the pet + bubble so the window can hug its content.
private struct PetContentSizeKey: PreferenceKey {
    static var defaultValue: CGSize { .zero }
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0, next.height > 0 { value = next }
    }
}

/// Layout width of the pet's speech bubble (widest one while two cross-fade).
private struct BubbleWidthKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The full floating window content: a chat bubble above the pet. Per-window
/// fields (mood/petID/sessions/chatLine) come from `model`; global toggles and
/// the tap-interaction state still come from `PetController.shared`.
struct FloatingPetView: View {
    @ObservedObject var model: PetWindowModel
    @ObservedObject private var pet = PetController.shared
    @ObservedObject private var bubbleSettings = BubbleSettings.shared
    @ObservedObject private var appLang = AppLanguage.shared

    @State private var petDragging = false
    @State private var petDragStartOrigin: NSPoint = .zero
    @State private var petDragStartMouse: NSPoint = .zero

    var body: some View {
        VStack(spacing: 2) {
            if pet.showChat && model.petID != nil {
                // Gate on the sessions the bubble will actually show: if the
                // state/kind filters hide all of them, drawing AgentBubble
                // would leave an empty (off-centre, contentless) bubble.
                if (bubbleSettings.multiAgentBubbleEnabled
                    || AgentBubble.asking(model.sessions, settings: bubbleSettings) != nil)
                    && !AgentBubble.visible(model.sessions, settings: bubbleSettings).isEmpty {
                    alignedToPet(AgentBubble(sessions: model.sessions, petChat: true))
                } else if !model.chatLine.isEmpty {
                    alignedToPet(ChatBubble(text: model.chatLine,
                                            projectName: pet.splitPet ? model.projectName : nil,
                                            petChat: true))
                }
            }
            PetView(model: model, size: pet.petPoint)
                .overlay {
                    if model.petTapCount > 0 {
                        PetHearts(size: pet.petPoint)
                            .id(model.petTapCount)
                    }
                }
                .overlay(alignment: .top) {
                    if !model.petReactionLine.isEmpty {
                        Text(model.petReactionLine)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.85))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(.regularMaterial)
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                            .offset(y: -16)
                            .transition(.asymmetric(
                                insertion: .scale(scale: 0.5, anchor: .bottom).combined(with: .opacity),
                                removal: .opacity
                            ))
                    }
                }
                .scaleEffect(
                    x: model.isPetted ? 1.12 : 1.0,
                    y: model.isPetted ? 0.82 : 1.0,
                    anchor: .bottom
                )
                .animation(.interpolatingSpring(stiffness: 300, damping: 8), value: model.isPetted)
                .gesture(petDragOrTap)
                // Kept under its on-screen spot when the window is pushed back
                // onto the screen (offset doesn't change the measured size).
                .offset(x: model.petOffset)
                // The window jumps instantly, so the counter-shift must too:
                // animating it (outer spring on sessions.count) slid the pet
                // out of the window for a few frames.
                .animation(nil, value: model.petOffset)
        }
        .fixedSize(horizontal: true, vertical: true)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: model.petReactionLine)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: PetContentSizeKey.self, value: proxy.size)
            }
        )
        .onPreferenceChange(PetContentSizeKey.self) { [key = model.key] size in
            PetWindowController.shared.resizeToContent(size, forKey: key)
        }
        .onPreferenceChange(BubbleWidthKey.self) { bubbleWidth = $0 }
        .animation(.easeInOut(duration: 0.22), value: model.chatLine)
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: model.sessions.count)
        .animation(.easeInOut, value: pet.showChat)
        // Re-resolve bubble text when the app language changes at runtime.
        .environment(\.locale, appLang.locale)
        // An unseen pet runs no animation at all (sprite, dot, typewriter,
        // pulse, elapsed tick); it resumes as soon as the window is visible.
        .environment(\.animationsEnabled, pet.animationsEnabled && model.isOnScreen)
        .environment(\.petOnScreen, model.isOnScreen)
    }

    // Layout width of the bubble incl. padding (unaffected by offset/scale, so
    // no feedback loop with the shifts below).
    @State private var bubbleWidth: CGFloat = 0

    /// Horizontal padding around the pet's bubble.
    private static let bubblePadding: CGFloat = 10
    /// Min distance from the tail to the bubble's edge (corner radius + half tail).
    private static let tailClearance: CGFloat = 20

    private func alignedToPet<B: View>(_ bubble: B) -> some View {
        let layout = PetWindowGeometry.bubbleLayout(
            petOffset: model.petOffset, windowWidth: model.windowWidth, bubbleWidth: bubbleWidth,
            bubbleInset: Self.bubblePadding, tailClearance: Self.tailClearance)
        return bubble
            .padding(.horizontal, Self.bubblePadding).padding(.vertical, 6)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: BubbleWidthKey.self, value: proxy.size.width)
            })
            .environment(\.bubbleTailOffset, layout.tailShift)
            .offset(x: layout.bubbleShift)
            .animation(nil, value: layout.bubbleShift)
            .transition(AnyTransition.scale(scale: 0.6).combined(with: .opacity))
    }

    /// One gesture drives both interactions so they never fight: a drag past a
    /// small threshold moves the pet's window; a press that never crosses it is
    /// a tap (pet the pet). A plain `onTapGesture` here made the pet region
    /// interactive, which stopped `isMovableByWindowBackground` from dragging it
    /// (issue #55: "unable to move my pets"). We move the window by the cursor's
    /// screen-space delta so it tracks 1:1 without feeding back on itself.
    private var petDragOrTap: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if !petDragging {
                    if abs(value.translation.width) < 5 && abs(value.translation.height) < 5 { return }
                    petDragging = true
                    petDragStartOrigin = PetWindowController.shared.windowOrigin(forKey: model.key) ?? .zero
                    petDragStartMouse = NSEvent.mouseLocation
                }
                let now = NSEvent.mouseLocation
                PetWindowController.shared.moveWindow(
                    forKey: model.key,
                    to: NSPoint(x: petDragStartOrigin.x + now.x - petDragStartMouse.x,
                                y: petDragStartOrigin.y + now.y - petDragStartMouse.y))
            }
            .onEnded { _ in
                let wasDrag = petDragging
                petDragging = false
                if !wasDrag { model.petTap() }
            }
    }
}

// MARK: - Agent Bubble (structured rows for working/waiting)

/// Sessions sharing an agent kind collapse into one row when enabled.
private struct GroupedSession: Identifiable {
    let session: AgentSession   // highest-priority session in the group
    let count: Int              // total sessions sharing this agent kind
    var id: String { "\(session.groupKey)-\(session.id)" }
}

/// Speech bubble listing one row per (agentKind, project) group.
/// Applies filter/sort/cap from `BubbleSettings` before rendering.
/// `tailEdge` controls whether the pointer arrow points down (pet) or up (menu bar).
struct AgentBubble: View {
    let sessions: [AgentSession]
    var tailEdge: Edge = .bottom
    var petChat = false
    @ObservedObject private var settings = BubbleSettings.shared
    @Environment(\.bubbleTailOffset) private var tailOffset

    // attentionPriority is internal to AgentPetCore — use local rank
    private func rank(_ s: AgentState) -> Int {
        switch s { case .working: 4; case .waiting: 3; case .done: 2; case .registered: 1; case .idle: 0 }
    }

    /// Sessions the bubble shows under the user's kind/state filters.
    static func visible(_ sessions: [AgentSession], settings: BubbleSettings) -> [AgentSession] {
        sessions
            .filter { !settings.hiddenKinds.contains($0.agentKind) }
            .filter { settings.minStateFilter.includes($0.state) || $0.pendingApproval != nil }
    }

    /// The session whose permission prompt takes over the bubble: the one that
    /// has waited longest. Rotation, grouping or the row cap must not hide it.
    static func asking(_ sessions: [AgentSession], settings: BubbleSettings) -> AgentSession? {
        visible(sessions, settings: settings)
            .filter { $0.pendingApproval != nil }
            .min { ($0.stateSince, $0.id) < ($1.stateSince, $1.id) }
    }

    private var groupedSessions: [GroupedSession] {
        // 1. Filter
        let filtered = Self.visible(sessions, settings: settings)

        // 2. Sort (grouped mode always sorts by kind first)
        var sorted = filtered
        let sortByKind = settings.sessionGrouping == .byKind || settings.groupByKind
        if sortByKind {
            sorted.sort {
                if $0.groupKey != $1.groupKey {
                    return $0.groupKey < $1.groupKey
                }
                if rank($0.state) != rank($1.state) { return rank($0.state) > rank($1.state) }
                return $0.updatedAt > $1.updatedAt
            }
        } else {
            sorted.sort {
                if rank($0.state) != rank($1.state) { return rank($0.state) > rank($1.state) }
                return $0.updatedAt > $1.updatedAt
            }
        }

        // 3. Collapse by agent kind when grouped (highest-priority session per kind).
        var result: [GroupedSession]
        if settings.sessionGrouping == .byKind {
            var seen: [String: Int] = [:]
            result = []
            for s in sorted {
                if let idx = seen[s.groupKey] {
                    result[idx] = GroupedSession(session: result[idx].session, count: result[idx].count + 1)
                } else {
                    seen[s.groupKey] = result.count
                    result.append(GroupedSession(session: s, count: 1))
                }
            }
        } else {
            result = sorted.map { GroupedSession(session: $0, count: 1) }
        }

        // 4. Cap to maxSessions (list/compact); carousel shows all groups.
        if settings.displayMode == .carousel {
            return result
        }
        return Array(result.prefix(settings.maxSessions))
    }

    private var totalSessionCount: Int {
        groupedSessions.reduce(0) { $0 + $1.count }
    }

    private var isPetChat: Bool { tailEdge == .bottom }
    private var usesNarrowPetChatWidth: Bool {
        petChat && settings.displayMode != .compact
    }
    // Capsule for single visible row; rounded rect when taller or carousel dots are shown.
    private var useCapsule: Bool {
        isPetChat && groupedSessions.count <= 1 && settings.displayMode != .compact
            && Self.asking(sessions, settings: settings) == nil
    }

    var body: some View {
        let fill = bubbleFill
        let stroke = borderColor

        VStack(spacing: 0) {
            if tailEdge == .top {
                Triangle()
                    .fill(fill)
                    .frame(width: 12, height: 7)
                    .scaleEffect(x: 1, y: -1)
            }
            VStack(alignment: .leading, spacing: isPetChat ? 4 : 5) {
                bubbleContent
            }
            .padding(.horizontal, 12)
            .padding(.vertical, isPetChat ? 7 : 9)
            .background {
                if useCapsule {
                    Capsule().fill(fill)
                } else {
                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(fill)
                }
            }
            .overlay {
                if useCapsule {
                    Capsule().strokeBorder(stroke, lineWidth: 1)
                } else {
                    RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(stroke, lineWidth: 1)
                }
            }
            .compositingGroup()
            .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
            if tailEdge == .bottom {
                Triangle()
                    .fill(fill)
                    .frame(width: 12, height: 7)
                    .offset(x: tailOffset)
            }
        }
        .fixedSize(horizontal: isPetChat && !usesNarrowPetChatWidth, vertical: true)
        .frame(maxWidth: usesNarrowPetChatWidth ? 260 : 420, alignment: .leading)
    }

    /// Inner content width cap (bubble max minus horizontal padding).
    static let contentMaxWidth: CGFloat = 396
    /// Compact pet-row width cap. Non-compact pet chat is capped at 260pt overall (236pt content).
    static let petContentMaxWidth: CGFloat = 320

    private var bubbleFill: Color {
        switch settings.theme {
        case .light:  return Color.white.opacity(settings.opacity)
        case .dark:   return Color(nsColor: .windowBackgroundColor).opacity(settings.opacity)
        case .system: return Color(nsColor: .textBackgroundColor).opacity(settings.opacity)
        }
    }

    private var borderColor: Color {
        switch settings.theme {
        case .light:  return .black.opacity(0.06)
        case .dark:   return .white.opacity(0.12)
        case .system: return Color.primary.opacity(0.08)
        }
    }

    @ViewBuilder
    private var bubbleContent: some View {
        if let session = Self.asking(sessions, settings: settings) {
            AgentRow(session: session, count: 1, chatStyle: isPetChat)
        } else {
            sessionRows
        }
    }

    @ViewBuilder
    private var sessionRows: some View {
        switch settings.displayMode {
        case .list:
            ForEach(groupedSessions) { group in
                AgentRow(session: group.session, count: group.count, chatStyle: isPetChat)
            }
        case .carousel:
            BubbleCarousel(groups: groupedSessions, chatStyle: isPetChat)
        case .compact:
            BubbleCompactLayout(
                groups: groupedSessions,
                totalCount: totalSessionCount,
                chatStyle: isPetChat,
                textColor: textColor
            )
        }
    }

    private func textColor(_ opacity: Double) -> Color {
        switch settings.theme {
        case .light:  return .black.opacity(opacity)
        case .dark:   return .white.opacity(opacity)
        case .system: return Color.primary.opacity(opacity)
        }
    }
}

// MARK: - Carousel (one agent at a time)

private struct BubbleCarousel: View {
    let groups: [GroupedSession]
    var chatStyle: Bool = false
    @ObservedObject private var settings = BubbleSettings.shared
    @Environment(\.petOnScreen) private var onScreen
    @State private var index = 0
    /// Live number of groups, refreshed on every render. The rotation timer's
    /// closure captures a copy of this view, so reading `groups.count` there
    /// sees the count from when the timer was armed (and each `step` re-arms
    /// it from that same stale copy). A reference box is shared by all copies.
    @State private var live = LiveCount()
    @State private var timer: Timer?
    @State private var dragOffset: CGFloat = 0

    private static let interval: TimeInterval = 3.0
    private static let swipeThreshold: CGFloat = 32

    /// `index` wrapped to the groups on screen now, so a render between a
    /// group dropping out and `onChange` resetting `index` never reads past
    /// the end (which drew an empty bubble).
    private var shownIndex: Int { CarouselIndex.shown(index, count: groups.count) }

    var body: some View {
        let _ = live.value = groups.count
        VStack(alignment: .leading, spacing: chatStyle ? 4 : 5) {
            Group {
                if let group = groups[safe: shownIndex] {
                    AgentRow(session: group.session, count: group.count, chatStyle: chatStyle)
                        .id(group.id)
                        .transition(.opacity)
                }
            }
            .offset(x: dragOffset)
            .animation(.easeInOut(duration: 0.35), value: shownIndex)
            .clipped()

            if groups.count > 1 {
                HStack(spacing: 4) {
                    Spacer(minLength: 0)
                    ForEach(0..<groups.count, id: \.self) { i in
                        Circle()
                            .fill(i == shownIndex ? dotActive : dotInactive)
                            .frame(width: 4, height: 4)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .contentShape(Rectangle())
        .background {
            if groups.count > 1 {
                HorizontalSwipeReader(
                    onSwipeLeft: { step(by: 1) },
                    onSwipeRight: { step(by: -1) }
                )
            }
        }
        .highPriorityGesture(swipeGesture)
        .onAppear { syncTimer() }
        .onDisappear { stopTimer() }
        .onChange(of: onScreen) { _ in syncTimer() }
        .onChange(of: groups.map(\.id)) { _ in
            index = 0
            dragOffset = 0
            syncTimer()
        }
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard groups.count > 1 else { return }
                dragOffset = value.translation.width
            }
            .onEnded { value in
                guard groups.count > 1 else {
                    dragOffset = 0
                    return
                }
                let tx = value.translation.width
                if tx <= -Self.swipeThreshold {
                    step(by: 1)
                } else if tx >= Self.swipeThreshold {
                    step(by: -1)
                }
                withAnimation(.easeOut(duration: 0.2)) { dragOffset = 0 }
            }
    }

    private func dotColor(_ opacity: Double) -> Color {
        switch settings.theme {
        case .light:  return .black.opacity(opacity)
        case .dark:   return .white.opacity(opacity)
        case .system: return Color.primary.opacity(opacity)
        }
    }

    private var dotActive: Color { dotColor(0.7) }
    private var dotInactive: Color { dotColor(0.25) }

    private func step(by delta: Int) {
        let count = live.value
        guard count > 1 else { return }
        withAnimation(.easeInOut(duration: 0.35)) {
            index = CarouselIndex.step(index, by: delta, count: count)
        }
        syncTimer()
    }

    private func syncTimer() {
        stopTimer()
        guard groups.count > 1, onScreen else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { _ in
            Task { @MainActor in step(by: 1) }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

/// Mutable box so every copy of `BubbleCarousel` reads the same live value.
@MainActor
private final class LiveCount {
    var value = 0
}

/// Carousel page arithmetic, kept pure so it can be unit tested.
enum CarouselIndex {
    /// The page to draw for a stored `index` that may be stale (past the end).
    static func shown(_ index: Int, count: Int) -> Int {
        count > 0 ? ((index % count) + count) % count : 0
    }

    /// The page after moving `delta` steps, wrapping within `count` pages.
    static func step(_ index: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return shown(index + delta, count: count)
    }
}

// MARK: - Trackpad horizontal swipe (scroll wheel)

/// Captures two-finger horizontal trackpad swipes inside the carousel bubble.
private struct HorizontalSwipeReader: NSViewRepresentable {
    let onSwipeLeft: () -> Void
    let onSwipeRight: () -> Void

    func makeNSView(context: Context) -> HorizontalSwipeNSView {
        let view = HorizontalSwipeNSView()
        view.onSwipeLeft = onSwipeLeft
        view.onSwipeRight = onSwipeRight
        return view
    }

    func updateNSView(_ nsView: HorizontalSwipeNSView, context: Context) {
        nsView.onSwipeLeft = onSwipeLeft
        nsView.onSwipeRight = onSwipeRight
    }
}

private final class HorizontalSwipeNSView: NSView {
    var onSwipeLeft: (() -> Void)?
    var onSwipeRight: (() -> Void)?
    private var accumulatedX: CGFloat = 0
    private var lastFireAt: TimeInterval = 0

    override var acceptsFirstResponder: Bool { true }

    override func scrollWheel(with event: NSEvent) {
        guard abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) else { return }

        accumulatedX += event.scrollingDeltaX
        let ended = event.phase == .ended || event.phase == .cancelled
            || event.momentumPhase == .ended || event.momentumPhase == .cancelled
        guard ended else { return }

        let threshold: CGFloat = 28
        if accumulatedX <= -threshold {
            fireSwipe(left: true)
        } else if accumulatedX >= threshold {
            fireSwipe(left: false)
        }
        accumulatedX = 0
    }

    private func fireSwipe(left: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFireAt > 0.35 else { return }
        lastFireAt = now
        Task { @MainActor in
            if left { onSwipeLeft?() } else { onSwipeRight?() }
        }
    }
}

// MARK: - Compact (summary header + 2 rows + fold)

private struct BubbleCompactLayout: View {
    let groups: [GroupedSession]
    let totalCount: Int
    var chatStyle: Bool = false
    let textColor: (Double) -> Color
    @ObservedObject private var settings = BubbleSettings.shared
    @State private var expanded = false

    private let visibleRows = 2

    var body: some View {
        VStack(alignment: .leading, spacing: chatStyle ? 4 : 5) {
            Text(summaryLabel)
                .font(.system(size: settings.fontSize.secondaryPt, weight: .semibold))
                .foregroundStyle(textColor(0.45))

            ForEach(visibleGroups) { group in
                AgentRow(session: group.session, count: group.count, chatStyle: chatStyle)
            }

            if hiddenCount > 0 {
                Button(action: { withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() } }) {
                    Text(expanded ? "Show less" : "+\(hiddenCount) more")
                        .font(.system(size: settings.fontSize.secondaryPt, weight: .medium))
                        .foregroundStyle(textColor(0.5))
                }
                .buttonStyle(.plain)
            }
        }
        .onChange(of: groups.map(\.id)) { _ in expanded = false }
    }

    private var summaryLabel: String {
        let n = totalCount
        let kinds = groups.count
        if kinds <= 1 {
            return "\(n) agent\(n == 1 ? "" : "s")"
        }
        return "\(n) agent\(n == 1 ? "" : "s") · \(kinds) kind\(kinds == 1 ? "" : "s")"
    }

    private var visibleGroups: [GroupedSession] {
        expanded ? groups : Array(groups.prefix(visibleRows))
    }

    private var hiddenCount: Int {
        max(0, groups.count - visibleRows)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - Animated status text

/// Renders a status message that erases-then-retypes on change, then settles
/// into either an ellipsis cycle (`Brewing…`) or a shimmer sweep (plain text).
///
/// Erase: drop the trailing word every `ERASE_INTERVAL` until empty.
/// Type: append one char of the new message every `TYPE_INTERVAL`.
/// Stable: ellipsis-suffixed messages cycle `.`/`..`/`...`; others shimmer.
private struct AnimatedStatusText: View {
    let message: String
    let font: Font
    let color: Color
    /// When false, render the message plainly with no erase/retype, ellipsis
    /// cycle, or shimmer — used for terminal states like "Shipped!" where the
    /// dot alone should carry the motion.
    var animated: Bool = true

    private static let ellipsisFrames = [".", "..", "..."]

    @State private var displayed = ""
    /// Widest of the outgoing/incoming text — reserved (invisibly) so the
    /// erase/retype animation never shrinks or grows the bubble mid-flight.
    @State private var reserveText = ""
    @State private var baseText = ""
    @State private var hasEllipsis = false
    @State private var isStable = false
    @State private var dotFrame = 0

    @State private var typeTarget: [Character] = []
    @State private var typeIndex = 0
    @State private var lastRestart = Date.distantPast

    @State private var eraseTimer: Timer?
    @State private var typeTimer: Timer?
    @State private var dotTimer: Timer?

    var body: some View {
        if !animated {
            Text(message)
                .font(font)
                .foregroundStyle(color)
        } else {
            animatedBody
        }
    }

    private var animatedBody: some View {
        ZStack(alignment: .leading) {
            if !isStable {
                // Reserved-width ghost: holds the bubble at the wider of the
                // outgoing/incoming text for the whole erase→type transition.
                Text(reserveText).font(font).opacity(0)
            }
            content
        }
        // Appear shows the message at once: in carousel mode every rotation
        // (every few seconds) re-creates the row, and retyping it each time
        // was a steady stream of per-character re-renders. The typewriter is
        // kept for actual message changes.
        .onAppear { snap(to: message) }
        .onChange(of: message) { restart(to: $0) }
        .onDisappear { cancelAll() }
    }

    @ViewBuilder
    private var content: some View {
        if isStable && hasEllipsis {
            ZStack(alignment: .leading) {
                // Reserves width for the longest frame ("...") so the
                // cycling suffix never resizes the bubble.
                Text(baseText + "...").font(font).opacity(0)
                Text(baseText + Self.ellipsisFrames[dotFrame])
                    .font(font)
                    .foregroundStyle(color)
            }
        } else if isStable {
            Text(displayed).font(font).foregroundStyle(color)
        } else {
            Text(displayed)
                .font(font)
                .foregroundStyle(color)
        }
    }

    // MARK: Phase transitions

    private func restart(to newMessage: String) {
        let now = Date()
        let rapid = now.timeIntervalSince(lastRestart) < SNAP_WINDOW
        lastRestart = now
        if rapid && !displayed.isEmpty {
            snap(to: newMessage)
            return
        }
        reserveText = newMessage.count >= displayed.count ? newMessage : displayed
        cancelAll()
        isStable = false
        if displayed.isEmpty {
            startTyping(newMessage)
        } else {
            startErasing(to: newMessage)
        }
    }

    /// Shows `newMessage` immediately in its stable phase (no erase/retype).
    private func snap(to newMessage: String) {
        cancelAll()
        setTarget(newMessage)
        typeIndex = typeTarget.count
        displayed = String(typeTarget)
        enterStablePhase()
    }

    /// Splits off the trailing ellipsis and sets what the typewriter will type.
    private func setTarget(_ newMessage: String) {
        let stripped = Self.stripEllipsis(newMessage)
        baseText = stripped.text
        hasEllipsis = stripped.hasEllipsis
        typeTarget = Array(hasEllipsis ? stripped.text : newMessage)
    }

    private func startErasing(to newMessage: String) {
        eraseTimer = Timer.scheduledTimer(withTimeInterval: ERASE_INTERVAL, repeats: true) { _ in
            Task { @MainActor in eraseStep(to: newMessage) }
        }
    }

    private func eraseStep(to newMessage: String) {
        var words = displayed.split(separator: " ", omittingEmptySubsequences: false)
        words.removeLast()
        displayed = words.joined(separator: " ")
        if displayed.isEmpty {
            eraseTimer?.invalidate()
            eraseTimer = nil
            startTyping(newMessage)
        }
    }

    private func startTyping(_ newMessage: String) {
        setTarget(newMessage)
        typeIndex = 0
        displayed = ""
        typeTimer = Timer.scheduledTimer(withTimeInterval: TYPE_INTERVAL, repeats: true) { _ in
            Task { @MainActor in typeStep() }
        }
    }

    private func typeStep() {
        guard typeIndex < typeTarget.count else {
            typeTimer?.invalidate()
            typeTimer = nil
            enterStablePhase()
            return
        }
        displayed.append(typeTarget[typeIndex])
        typeIndex += 1
    }

    private func enterStablePhase() {
        isStable = true
        guard hasEllipsis else { return }
        dotFrame = 0
        dotTimer = Timer.scheduledTimer(withTimeInterval: DOT_CYCLE_INTERVAL, repeats: true) { _ in
            Task { @MainActor in
                dotFrame = (dotFrame + 1) % Self.ellipsisFrames.count
            }
        }
    }

    private func cancelAll() {
        eraseTimer?.invalidate(); eraseTimer = nil
        typeTimer?.invalidate(); typeTimer = nil
        dotTimer?.invalidate(); dotTimer = nil
    }

    private static func stripEllipsis(_ text: String) -> (text: String, hasEllipsis: Bool) {
        if text.hasSuffix("…") {
            return (String(text.dropLast()).trimmingCharacters(in: .whitespaces), true)
        }
        if text.hasSuffix("...") {
            return (String(text.dropLast(3)).trimmingCharacters(in: .whitespaces), true)
        }
        return (text, false)
    }
}


/// One row per agent session. Iterates `BubbleSettings.effectiveLayout` tokens
/// in order on a single line; project/title shrink before the message does.
private struct AgentRow: View {
    let session: AgentSession
    var count: Int = 1
    var chatStyle: Bool = false
    @ObservedObject private var settings = BubbleSettings.shared
    @ObservedObject private var bubbleMsgs = BubbleMessages.shared
    @ObservedObject private var projectNames = ProjectNameStore.shared
    @Environment(\.animationsEnabled) private var animationsEnabled

    private var primaryPt: CGFloat { settings.fontSize.primaryPt }
    private var secondaryPt: CGFloat { settings.fontSize.secondaryPt }
    private var iconPt: CGFloat { settings.fontSize.iconPt }
    private var rowMaxWidth: CGFloat {
        chatStyle ? AgentBubble.petContentMaxWidth : AgentBubble.contentMaxWidth
    }

    private var isWaiting: Bool { session.state == .waiting }

    /// Any displayed session whose terminal we know can be jumped to, whatever
    /// its state (working, waiting, done). Its tab may still be open.
    private var canFocusTerminal: Bool {
        session.terminalProgram != nil
    }

    /// Same orange used for the waiting state dot — applied to the message
    /// text too, so "waiting for input" reads as urgent at a glance.
    private static let waitingColor = Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0)

    @ViewBuilder
    var body: some View {
        Group {
            if let pending = session.pendingApproval {
                PendingApprovalRow(session: session, pending: pending, chatStyle: chatStyle)
                    .id(pending.requestId)
            } else {
                rowBody
            }
        }
        .modifier(RowInteraction(sessionId: session.id, canFocus: canFocusTerminal))
    }

    private var rowBody: some View {
        let visible = settings.effectiveLayout.tokens.filter { $0.isVisible && tokenHasValue($0.token) }

        return HStack(alignment: .center, spacing: 4) {
            if visible.contains(where: { $0.token == .dot }) {
                tokenView(for: .dot)
            }
            HStack(alignment: .center, spacing: 4) {
                ForEach(visible.filter { $0.token != .dot }) { item in
                    tokenView(for: item.token)
                }
                if count > 1 {
                    Text("×\(count)")
                        .font(.system(size: settings.fontSize.secondaryPt, weight: .semibold))
                        .foregroundStyle(textColor(0.5))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(textColor(0.08))
                        )
                }
            }
        }
        .frame(maxWidth: rowMaxWidth, alignment: .leading)
    }

    @ViewBuilder
    private func tokenView(for token: BubbleToken) -> some View {
        switch token {
        case .dot:
            StateDot(color: stateDotColor, spins: dotSpins, style: settings.dotStyle)
        case .icon:
            if session.agentKind == .unknown, let name = session.agentName {
                CustomAgentIcon(name: name, size: iconPt)
            } else {
                ResolvedIconView(
                    choice: settings.iconChoice(for: session.agentKind),
                    size: iconPt
                )
            }
        case .title:
            if let title = session.title {
                Text(title)
                    .font(.system(size: primaryPt, weight: .semibold))
                    .foregroundStyle(textColor(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
            }
        case .project:
            Text(projectName)
                .font(.system(size: primaryPt, weight: .medium))
                .foregroundStyle(textColor(0.82))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
        case .separator:
            Text(settings.separatorChar)
                .font(.system(size: primaryPt, weight: .regular))
                .foregroundStyle(textColor(0.35))
        case .message:
            AnimatedStatusText(
                message: messageText,
                font: .system(size: primaryPt, weight: isWaiting ? .semibold : .medium),
                color: isWaiting ? Self.waitingColor : textColor(0.82),
                animated: animationsEnabled && session.state != .done
            )
            .modifier(WaitingTextFlash(active: isWaiting && animationsEnabled))
            .lineLimit(1)
            .truncationMode(.tail)
            .layoutPriority(1)
            .fixedSize(horizontal: false, vertical: true)
        case .stateLabel:
            Text(session.state.rawValue.capitalized)
                .font(.system(size: secondaryPt, weight: .regular))
                .foregroundStyle(textColor(0.55))
        case .model:
            if let model = session.model {
                Text(model)
                    .font(.system(size: secondaryPt, weight: .semibold))
                    .foregroundStyle(textColor(0.5))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        Capsule()
                            .fill(textColor(0.08))
                    )
                    .layoutPriority(-1)
            }
        case .elapsed:
            if animationsEnabled {
                // Tick live, but only as often as the label can change: every
                // second under a minute, then on minute boundaries ("3m",
                // "1h 5m"), instead of a 1 Hz re-render per row forever.
                TimelineView(ElapsedSchedule(since: session.stateSince)) { context in
                    Text(elapsedString(since: session.stateSince, now: context.date))
                        .font(.system(size: secondaryPt, weight: .regular))
                        .foregroundStyle(textColor(0.45))
                        .monospacedDigit()
                }
            } else {
                Text(elapsedString(since: session.stateSince, now: Date()))
                    .font(.system(size: secondaryPt, weight: .regular))
                    .foregroundStyle(textColor(0.45))
                    .monospacedDigit()
            }
        }
    }

    private func tokenHasValue(_ token: BubbleToken) -> Bool {
        if token == .title { return session.title != nil }
        if token == .model { return session.model != nil }
        return true
    }

    private func textColor(_ opacity: Double) -> Color {
        switch settings.theme {
        case .light:  return .black.opacity(opacity)
        case .dark:   return .white.opacity(opacity)
        case .system: return Color.primary.opacity(opacity)
        }
    }

    private var projectName: String {
        session.project.map { projectNames.label(for: $0) } ?? session.id
    }

    private var messageText: String {
        let mood = moodFor(session.state)
        // Working shows the live activity from the hook ("Editing X…"); a custom
        // working line, if set, still overrides it.
        if mood == .working {
            if bubbleMsgs.source == .custom {
                let custom = bubbleMsgs.line(for: session.agentKind, mood: .working, seed: session.id)
                if !custom.isEmpty { return custom }
            }
            let m = session.message?.trimmingCharacters(in: .whitespaces) ?? ""
            if !m.isEmpty { return m }
            return ActivityFormatter.stateMessage(for: session.state)
                ?? session.state.rawValue.capitalized
        }
        // done / waiting / idle: always use the bubble message (custom when set,
        // otherwise the localized built-in default). The hook's own message is
        // unlocalized (a separate process), so we never fall back to it here.
        let line = bubbleMsgs.line(for: session.agentKind, mood: mood, seed: session.id)
        if !line.isEmpty { return line }
        return ActivityFormatter.stateMessage(for: session.state)
            ?? session.state.rawValue.capitalized
    }

    private func moodFor(_ state: AgentState) -> PetMood {
        switch state {
        case .working, .registered: return .working
        case .waiting:              return .waiting
        case .done:                 return .done
        case .idle:                 return .idle
        }
    }

    private var dotSpins: Bool {
        switch session.state {
        case .working, .waiting, .registered, .done: return true
        case .idle:                                  return false
        }
    }

    private var stateDotColor: Color {
        switch session.state {
        case .working, .registered: return Color(red: 0x3B / 255.0, green: 0x82 / 255.0, blue: 0xF6 / 255.0)
        case .waiting:              return Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0)
        case .done:                 return Color(red: 0.13, green: 0.77, blue: 0.37)
        case .idle:                 return Color(red: 0x6B / 255.0, green: 0x72 / 255.0, blue: 0x80 / 255.0)
        }
    }

    private func elapsedString(since date: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        if s < ELAPSED_SECONDS_LIMIT { return "\(s)s" }
        let m = s / 60
        if m < 60  { return "\(m)m" }
        return "\(m / 60)h \(m % 60)m"
    }
}

// MARK: - Pending approval row

private struct DetailBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}

/// Row shown instead of the normal status line while the agent's permission
/// prompt is open: what it wants to run, or the questions it is asking.
struct PendingApprovalRow: View {
    let session: AgentSession
    let pending: PendingApproval
    var chatStyle: Bool = false
    @ObservedObject private var settings = BubbleSettings.shared
    @State private var expanded: Bool
    @State private var questionIndex = 0
    @State private var picked: [String] = []
    @State private var answers: [String: [String]] = [:]
    /// False just after the buttons change, so a click aimed at what was there
    /// before (another request, "Show all", the last question) is ignored.
    @State private var armed = false
    /// Bottom edge of the expanded text inside its scroll area.
    @State private var detailBottom: CGFloat = .infinity

    private static let waitingColor = Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0)
    private static let allowColor = Color(red: 0.13, green: 0.77, blue: 0.37)
    private static let denyColor = Color(red: 0.86, green: 0.23, blue: 0.23)
    private static let maxDetailHeight: CGFloat = 180
    private static let maxQuestionHeight: CGFloat = 300

    init(session: AgentSession, pending: PendingApproval, chatStyle: Bool = false, expanded: Bool = false) {
        self.session = session
        self.pending = pending
        self.chatStyle = chatStyle
        _expanded = State(initialValue: expanded)
    }

    private var rowMaxWidth: CGFloat {
        chatStyle ? AgentBubble.petContentMaxWidth : AgentBubble.contentMaxWidth
    }

    /// Allow only shows once everything being approved is on screen.
    private var showsWholeDetail: Bool { expanded || PermissionPrompt.fitsInRow(pending.detail) }
    private var canAllow: Bool { !expanded || detailBottom <= Self.maxDetailHeight + 4 }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(Self.waitingColor).frame(width: 8, height: 8)
                Text(verbatim: title)
                    .font(.system(size: settings.fontSize.primaryPt, weight: .semibold))
                    .foregroundStyle(textColor(0.82))
                    .lineLimit(1)
            }
            if pending.questions.indices.contains(questionIndex) {
                questionView(pending.questions[questionIndex])
            } else {
                detailView
            }
        }
        .frame(maxWidth: rowMaxWidth, alignment: .leading)
        .task(id: "\(expanded) \(questionIndex)") {
            armed = false
            try? await Task.sleep(nanoseconds: 700_000_000)
            if !Task.isCancelled { armed = true }
        }
    }

    private func whenArmed(_ action: @escaping () -> Void) -> () -> Void {
        { if armed { action() } }
    }

    private var title: String {
        let project = session.project.map { ProjectNameStore.shared.label(for: $0) }
        let what = pending.questions.isEmpty
            ? pending.toolName : NSLocalizedString("Question", comment: "The agent is asking the user something")
        return [project, what].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Commands and file edits

    @ViewBuilder
    private var detailView: some View {
        if expanded {
            ScrollView(.vertical) {
                detailText.fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: DetailBottomKey.self,
                                               value: geo.frame(in: .named("approvalDetail")).maxY)
                    })
            }
            .coordinateSpace(name: "approvalDetail")
            .frame(maxHeight: Self.maxDetailHeight)
            .onPreferenceChange(DetailBottomKey.self) { bottom in
                Task { @MainActor in detailBottom = bottom }
            }
        } else if showsWholeDetail {
            detailText.fixedSize(horizontal: false, vertical: true)
        } else {
            detailText.lineLimit(2).truncationMode(.tail)
        }
        HStack(spacing: 6) {
            if showsWholeDetail {
                pill(NSLocalizedString("Allow", comment: "Approve a pending tool call"), tint: Self.allowColor) {
                    resolve(ApprovalReply(.allow))
                }
                .disabled(!canAllow)
                .opacity(canAllow ? 1 : 0.4)
            } else {
                pill(NSLocalizedString("Show all", comment: "Expand a long command before approving it"),
                     tint: textColor(0.7)) {
                    armed = false
                    expanded = true
                }
            }
            pill(NSLocalizedString("Deny", comment: "Reject a pending tool call"), tint: Self.denyColor) {
                resolve(ApprovalReply(.deny))
            }
            if !canAllow {
                Text("Scroll to the end to allow")
                    .font(.system(size: settings.fontSize.secondaryPt))
                    .foregroundStyle(textColor(0.5))
            }
        }
    }

    private var detailText: some View {
        Text(verbatim: pending.detail)
            .font(.system(size: settings.fontSize.secondaryPt, design: .monospaced))
            .foregroundStyle(textColor(0.82))
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Questions

    @ViewBuilder
    private func questionView(_ question: PermissionQuestion) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: PermissionPrompt.visible(question.question))
                    .font(.system(size: settings.fontSize.primaryPt))
                    .foregroundStyle(textColor(0.82))
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(question.options, id: \.label) { option in
                    optionButton(option, in: question)
                }
            }
        }
        .frame(maxHeight: Self.maxQuestionHeight)
        HStack(spacing: 6) {
            if question.multiSelect, !picked.isEmpty {
                let isLast = questionIndex == pending.questions.count - 1
                pill(isLast ? NSLocalizedString("Send", comment: "Send the chosen answers")
                            : NSLocalizedString("Next", comment: "Go to the next question"),
                     tint: Self.allowColor) { answer(question, with: picked) }
            }
            Text("Another answer? Type it in the terminal.")
                .font(.system(size: settings.fontSize.secondaryPt))
                .foregroundStyle(textColor(0.5))
        }
    }

    private func optionButton(_ option: PermissionQuestion.Option, in question: PermissionQuestion) -> some View {
        let isPicked = picked.contains(option.label)
        return Button {
            guard armed else { return }
            guard question.multiSelect else { return answer(question, with: [option.label]) }
            if isPicked { picked.removeAll { $0 == option.label } } else { picked.append(option.label) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if question.multiSelect {
                    Image(systemName: isPicked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(isPicked ? Self.allowColor : textColor(0.5))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: PermissionPrompt.visible(option.label))
                        .font(.system(size: settings.fontSize.secondaryPt, weight: .semibold))
                        .foregroundStyle(textColor(0.82))
                    if !option.description.isEmpty {
                        Text(verbatim: PermissionPrompt.visible(option.description))
                            .font(.system(size: settings.fontSize.secondaryPt))
                            .foregroundStyle(textColor(0.6))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(textColor(0.07)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func answer(_ question: PermissionQuestion, with labels: [String]) {
        // Keep the order the options were offered in.
        answers[question.question] = question.options.map(\.label).filter(labels.contains)
        picked = []
        if questionIndex < pending.questions.count - 1 {
            armed = false
            questionIndex += 1
        } else {
            resolve(ApprovalReply(.allow, answers: answers))
        }
    }

    // MARK: Shared

    private func resolve(_ reply: ApprovalReply) {
        AppDaemon.shared.resolveApproval(sessionId: session.id, requestId: pending.requestId, reply: reply)
    }

    private func pill(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: whenArmed(action)) {
            Text(title)
                .font(.system(size: settings.fontSize.secondaryPt, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Capsule().fill(tint.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }

    private func textColor(_ opacity: Double) -> Color {
        switch settings.theme {
        case .light:  return .black.opacity(opacity)
        case .dark:   return .white.opacity(opacity)
        case .system: return Color.primary.opacity(opacity)
        }
    }
}

/// Row-level interaction for a live session: a subtle hover highlight so it's
/// clear which row is under the pointer, plus a tap that focuses the session's
/// terminal. The highlight is drawn with a negative inset so it doesn't shift
/// the row's layout. Applied to normal and pending-approval rows alike; the
/// Allow/Deny buttons inside a pending row keep their own taps.
private struct RowInteraction: ViewModifier {
    let sessionId: String
    let canFocus: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(highlight)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .modifier(TapToFocus(sessionId: sessionId, enabled: canFocus))
    }

    @ViewBuilder
    private var highlight: some View {
        if canFocus && hovering {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.primary.opacity(0.10))
                .padding(.horizontal, -5)
                .padding(.vertical, -2)
        }
    }
}

private struct TapToFocus: ViewModifier {
    let sessionId: String
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content
                .onTapGesture { AppDaemon.shared.focusTerminal(sessionId: sessionId) }
                .help(NSLocalizedString("Click to open this terminal", comment: "bubble row focus-terminal hint"))
        } else {
            content
        }
    }
}

// MARK: - Simple Chat Bubble (celebrate / done / waiting fallback)

/// A plain speech bubble with a downward tail, used for celebrate/done lines.
/// Theme-aware (light/dark/system); reused by the Settings live preview.
/// When `projectName` is non-nil (split-pet mode), a small dimmed caption is
/// rendered above the main text so the window is identifiable.
struct ChatBubble: View {
    let text: String
    var projectName: String? = nil
    var petChat = false
    @ObservedObject private var settings = BubbleSettings.shared
    @Environment(\.bubbleTailOffset) private var tailOffset

    private var fill: Color {
        switch settings.theme {
        case .light:  return Color.white.opacity(settings.opacity)
        case .dark:   return Color(nsColor: .windowBackgroundColor).opacity(settings.opacity)
        case .system: return Color(nsColor: .textBackgroundColor).opacity(settings.opacity)
        }
    }

    private var textColor: Color {
        switch settings.theme {
        case .light:  return .black.opacity(0.85)
        case .dark:   return .white.opacity(0.85)
        case .system: return Color.primary.opacity(0.85)
        }
    }

    private var dimmedTextColor: Color {
        switch settings.theme {
        case .light:  return .black.opacity(0.45)
        case .dark:   return .white.opacity(0.45)
        case .system: return Color.primary.opacity(0.45)
        }
    }

    private var borderColor: Color {
        switch settings.theme {
        case .light:  return .black.opacity(0.06)
        case .dark:   return .white.opacity(0.12)
        case .system: return Color.primary.opacity(0.08)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 2) {
                if let name = projectName {
                    Text(name)
                        .font(.system(size: settings.fontSize.secondaryPt, weight: .regular))
                        .foregroundStyle(dimmedTextColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(text)
                    .font(.system(size: settings.fontSize.primaryPt, weight: .medium))
                    .foregroundStyle(textColor)
                    .contentTransition(.opacity)   // cross-fade text changes instead of a hard swap (no flicker)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(fill))
            .overlay(Capsule().strokeBorder(borderColor, lineWidth: 1))
            // Flatten to one layer so the shadow traces the capsule's
            // rounded silhouette instead of its rectangular bounding box
            // (SwiftUI draws boxy shadows on composed views otherwise).
            .compositingGroup()
            .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
            .fixedSize(horizontal: !petChat, vertical: true)
            Triangle()
                .fill(fill)
                .frame(width: 12, height: 7)
                .offset(x: tailOffset)
        }
        .fixedSize(horizontal: !petChat, vertical: true)
        .frame(maxWidth: petChat ? 260 : 420)
    }
}

// MARK: - State dot

/// State dot — either a flat color-coded circle, or a Claude-style asterisk
/// that spins smoothly while the agent is active (continuous rotation, not
/// frame substitution, which reads as flashing since glyph shapes differ in
/// weight/size). Idle/done sit still.
private struct StateDot: View {
    let color: Color
    let spins: Bool
    let style: BubbleSettings.DotStyle
    @Environment(\.animationsEnabled) private var animationsEnabled

    var body: some View {
        Group {
            if !animationsEnabled || !spins {
                // Static branch — no CALayer, no spin. Plain renders a flat
                // circle; Claude renders the resting glyph. Identical to the
                // pre-experiment off/idle path.
                switch style {
                case .plain:
                    Circle().fill(color).frame(width: 8, height: 8)
                case .claude:
                    glyph("✻")
                }
            } else {
                // Animated branch (animations on AND spinning) runs entirely in
                // Core Animation — the ring bloom / glyph cycle live on the
                // render server and never wake SwiftUI per frame.
                StateDotLayer(color: color, style: style)
                    .frame(width: 14, height: 14)
            }
        }
        // The active↔idle/done switch swaps to a wholly different view
        // (spinner ↔ static glyph/circle); never let an ambient animation
        // cross-fade that swap into a flash.
        .animation(nil, value: spins)
        .frame(width: 14, height: 14)
    }

    private func glyph(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(color)
    }
}

// MARK: - State dot (Core Animation)

/// SwiftUI bridge to the CALayer-backed state-dot animator. The bloom pulse
/// (`.plain`) and the glyph cycle (`.claude`) both run as `CAAnimation`s on the
/// render server, so — unlike a SwiftUI `TimelineView` — they do NOT force
/// SwiftUI to re-render the bubble view tree every frame. Only the animated
/// (animations-on + spinning) path is routed through here; the static paths
/// stay plain SwiftUI.
private struct StateDotLayer: NSViewRepresentable {
    let color: Color
    let style: BubbleSettings.DotStyle

    func makeNSView(context: Context) -> StateDotNSView {
        let view = StateDotNSView()
        view.configure(color: color, style: style)
        return view
    }

    func updateNSView(_ view: StateDotNSView, context: Context) {
        // Called on every SwiftUI re-render of the parent. `configure` is
        // idempotent: it only rebuilds layers / re-adds CAAnimations when the
        // color or style actually changed, so an unrelated re-render never
        // restarts (and visually jitters) the running animation.
        view.configure(color: color, style: style)
    }

    static func dismantleNSView(_ view: StateDotNSView, coordinator: ()) {
        view.teardown()
    }
}

/// A layer-backed view that animates the state dot purely in Core Animation.
/// `.plain` is a static center dot plus an expanding/fading ring; `.claude`
/// cycles six pre-rendered glyph images via a discrete keyframe animation.
final class StateDotNSView: NSView {
    private static let glyphFrames = ["✶", "✳", "✢", "✻", "✽", "✺"]
    private static let glyphInterval: TimeInterval = 0.15
    /// Rendered glyph frames keyed by color+scale. Rows are re-created on
    /// every carousel rotation, so re-rasterising six glyphs per row each time
    /// showed up as the top app-side cost. Only a handful of state colors
    /// exist, so this stays tiny.
    @MainActor private static var glyphCache: [String: [CGImage]] = [:]

    private var lastColor: NSColor?
    private var lastStyle: BubbleSettings.DotStyle?
    private var builtScale: CGFloat?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    /// Idempotent: rebuilds sublayers + re-adds animations only when `color` or
    /// `style` changed since the last call. SwiftUI re-renders of the parent
    /// therefore never churn the running CAAnimations.
    func configure(color: Color, style: BubbleSettings.DotStyle) {
        let nsColor = NSColor(color)
        if let lastColor, let lastStyle,
           lastColor == nsColor, lastStyle == style {
            return  // nothing relevant changed — leave the animation running.
        }
        lastColor = nsColor
        lastStyle = style
        rebuild(nsColor: nsColor, style: style)
    }

    private var currentScale: CGFloat { window?.backingScaleFactor ?? 2 }

    private func rebuild(nsColor: NSColor, style: BubbleSettings.DotStyle) {
        builtScale = currentScale
        let host = layer ?? CALayer()
        host.sublayers?.forEach { $0.removeFromSuperlayer() }
        host.removeAllAnimations()
        switch style {
        case .plain:
            buildPlain(on: host, nsColor: nsColor)
        case .claude:
            buildClaude(on: host, nsColor: nsColor)
        }
    }

    /// Center dot (8×8, static) + an expanding/fading ring (8×8) that scales
    /// 1→2.4 while fading 0.55→0, repeating forever — the bloom, with no blur
    /// and no per-frame SwiftUI/CPU cost.
    private func buildPlain(on host: CALayer, nsColor: NSColor) {
        let scale = currentScale
        let dotRect = centeredRect(side: 8)

        let ring = CALayer()
        ring.frame = dotRect
        ring.backgroundColor = nsColor.cgColor
        ring.cornerRadius = 4
        ring.contentsScale = scale
        ring.opacity = 0  // resting value once the animation completes
        host.addSublayer(ring)

        let center = CALayer()
        center.frame = dotRect
        center.backgroundColor = nsColor.cgColor
        center.cornerRadius = 4
        center.contentsScale = scale
        host.addSublayer(center)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 1.0
        scaleAnim.toValue = 2.4
        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.55
        opacityAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, opacityAnim]
        group.duration = 1.5
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.repeatCount = .infinity
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey: "bloom")
    }

    /// A single 14×14 content layer whose `contents` cycles through the six
    /// pre-rendered glyph images via a discrete keyframe animation.
    private func buildClaude(on host: CALayer, nsColor: NSColor) {
        let scale = currentScale
        // Key on the sRGB components, not `description` (its text format is
        // not a stable identity and can differ for equal colors).
        let rgba = nsColor.usingColorSpace(.sRGB).map {
            [$0.redComponent, $0.greenComponent, $0.blueComponent, $0.alphaComponent]
                .map { String(format: "%.4f", $0) }.joined(separator: ",")
        } ?? nsColor.description
        let cacheKey = "\(rgba)@\(scale)"
        let images: [CGImage]
        if let cached = Self.glyphCache[cacheKey] {
            images = cached
        } else {
            images = Self.glyphFrames.compactMap { glyphImage($0, color: nsColor, scale: scale) }
            Self.glyphCache[cacheKey] = images
        }

        let content = CALayer()
        content.frame = bounds
        content.contentsGravity = .center
        content.contentsScale = scale
        content.contents = images.first
        host.addSublayer(content)

        guard images.count > 1 else { return }
        let anim = CAKeyframeAnimation(keyPath: "contents")
        anim.calculationMode = .discrete
        anim.values = images
        anim.duration = Self.glyphInterval * Double(images.count)
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        anim.fillMode = .forwards
        content.add(anim, forKey: "glyphCycle")
    }

    /// Renders one glyph as a `CGImage` at backing scale.
    private func glyphImage(_ s: String, color: NSColor, scale: CGFloat) -> CGImage? {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 12),
            .foregroundColor: color,
        ]
        let str = NSAttributedString(string: s, attributes: attrs)
        let glyphSize = str.size()
        let pointSize = NSSize(width: max(glyphSize.width.rounded(.up), 1),
                               height: max(glyphSize.height.rounded(.up), 1))
        let image = NSImage(size: pointSize)
        image.lockFocus()
        str.draw(at: .zero)
        image.unlockFocus()
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private func centeredRect(side: CGFloat) -> CGRect {
        CGRect(x: (bounds.width - side) / 2,
               y: (bounds.height - side) / 2,
               width: side, height: side)
    }

    override func layout() {
        super.layout()
        // Keep sublayer frames centered if the host bounds change. The SwiftUI
        // `.frame(width:14,height:14)` fixes the size, so this is mostly a
        // safety net for the initial layout pass.
        guard let sublayers = layer?.sublayers else { return }
        if lastStyle == .claude {
            sublayers.forEach { $0.frame = bounds }
        } else {
            let dotRect = centeredRect(side: 8)
            sublayers.forEach { $0.frame = dotRect }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // Re-render at the new backing scale for crispness on display changes.
        // Skip when the scale is unchanged (e.g. the first attach to a window),
        // which otherwise rebuilt every freshly created dot a second time.
        let scale = currentScale
        if scale != builtScale, let style = lastStyle, let color = lastColor {
            rebuild(nsColor: color, style: style)
        }
    }

    /// Removes the running CAAnimations on teardown. Called from
    /// `StateDotLayer.dismantleNSView` (Swift 6 forbids touching this from a
    /// nonisolated `deinit`).
    func teardown() {
        layer?.removeAllAnimations()
        layer?.sublayers?.forEach { $0.removeAllAnimations() }
    }
}

// MARK: - Waiting text flash

/// Gently pulses row text opacity when waiting for input (no strikethrough).
/// Implemented as a short eased toggle on a timer rather than a SwiftUI
/// `repeatForever` animation: the latter re-renders the bubble at display rate
/// for as long as a session waits (often minutes), which was a steady CPU and
/// WindowServer cost. Here SwiftUI only animates ~30% of each cycle.
private struct WaitingTextFlash: ViewModifier {
    let active: Bool
    private static let cycle: TimeInterval = 1.0
    private static let fade: TimeInterval = 0.3
    @State private var dimmed = false
    @State private var timer: Timer?

    func body(content: Content) -> some View {
        content
            .opacity(active ? (dimmed ? 0.65 : 1.0) : 1.0)
            .onAppear { sync() }
            .onChange(of: active) { _ in sync() }
            .onDisappear { stop() }
    }

    private func sync() {
        stop()
        if active {
            let t = Timer(timeInterval: Self.cycle, repeats: true) { _ in
                Task { @MainActor in
                    withAnimation(.easeInOut(duration: Self.fade)) { dimmed.toggle() }
                }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        dimmed = false
    }
}

/// Timeline for the elapsed-time token: one entry per second while the label
/// shows seconds, then one per whole minute since `since`.
private struct ElapsedSchedule: TimelineSchedule {
    let since: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        var next = startDate
        let since = since
        return AnyIterator {
            let current = next
            let elapsed = max(0, current.timeIntervalSince(since))
            if elapsed < Double(ELAPSED_SECONDS_LIMIT - 1) {
                next = current.addingTimeInterval(1)
            } else {
                let intoMinute = elapsed.truncatingRemainder(dividingBy: 60)
                next = current.addingTimeInterval(60 - intoMinute)
            }
            return current
        }
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}
