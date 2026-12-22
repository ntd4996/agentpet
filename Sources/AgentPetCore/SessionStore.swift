import Foundation

/// In-memory store of agent sessions.
///
/// Pure logic, deliberately not thread-safe and free of wall-clock reads:
/// callers pass `now` so behaviour is deterministic and testable. The daemon
/// confines all access to a single queue (see issue #3).
public final class SessionStore {
    /// `done` sessions fall back to `idle` after this much quiet time.
    public var doneToIdleAfter: TimeInterval
    /// `idle` sessions are removed after this much quiet time.
    public var removeIdleAfter: TimeInterval
    /// Working/waiting sessions with no update for this long are removed: the
    /// agent almost certainly died without a `Stop` event.
    public var staleActiveAfter: TimeInterval
    /// A merely `registered` session (agent open but never started working) is
    /// dropped sooner: it reappears as `working` the moment the agent does
    /// anything, so a quiet/abandoned one shouldn't linger as "running".
    public var staleRegisteredAfter: TimeInterval

    public var archiveStore: SessionArchiveStore?

    /// Called with the request id whenever a session stops showing a pending
    /// approval, whatever the reason, so the waiting hook can be released.
    public var onApprovalDropped: ((String) -> Void)?

    private var byID: [String: AgentSession] = [:] {
        didSet {
            guard let onApprovalDropped else { return }
            for (id, old) in oldValue {
                if let requestId = old.pendingApproval?.requestId,
                   byID[id]?.pendingApproval?.requestId != requestId {
                    onApprovalDropped(requestId)
                }
            }
        }
    }

    public init(doneToIdleAfter: TimeInterval = 30,
                removeIdleAfter: TimeInterval = 600,
                staleActiveAfter: TimeInterval = 300,
                staleRegisteredAfter: TimeInterval = 90) {
        self.doneToIdleAfter = doneToIdleAfter
        self.removeIdleAfter = removeIdleAfter
        self.staleActiveAfter = staleActiveAfter
        self.staleRegisteredAfter = staleRegisteredAfter
    }

    /// Removes all sessions (e.g. after the user disconnects an integration).
    public func clear() {
        byID.removeAll()
    }

    /// Removes a single session (e.g. dismissing a stuck agent).
    public func remove(id: String) {
        byID.removeValue(forKey: id)
    }

    /// Updates the display title for a session. Called asynchronously after
    /// transcript title resolution completes off the main thread.
    public func updateTitle(id: String, title: String) {
        guard byID[id] != nil else { return }
        byID[id]?.title = title
    }

    /// Updates the display model for a session. Called asynchronously after
    /// an async transcript check resolves a `/model` switch mid-session,
    /// which hook payloads don't report.
    public func updateModel(id: String, model: String) {
        guard byID[id] != nil else { return }
        byID[id]?.model = model
    }

    /// Corrects a session's state after the fact — used when an async check
    /// (e.g. reading the transcript to see how Claude ended its turn)
    /// determines the state we set synchronously was wrong.
    ///
    /// Only applies when the session is *still* in `expected` state from the
    /// *same* transition (`since` matches `stateSince`): if a newer event has
    /// already moved the session on, this is a no-op — the correction targets
    /// a transition that no longer exists, and must never clobber fresher
    /// state. `stateSince` is preserved (this corrects the existing
    /// transition; it isn't a new one).
    public func refineState(id: String, from expected: AgentState, to refined: AgentState, since: Date) {
        guard var session = byID[id], session.state == expected, session.stateSince == since else { return }
        session.state = refined
        byID[id] = session
    }

    /// Applies an event, creating or updating the matching session.
    /// Returns the updated session, or `nil` if the event maps to no state.
    @discardableResult
    public func apply(_ event: AgentEvent, now: Date) -> AgentSession? {
        // A session-end event (agent quit/closed) removes the session at once,
        // so it doesn't linger as "done" until the idle timeout.
        if StateMapper.isSessionEnd(for: event.agentKind, eventName: event.eventName) {
            if let session = byID[event.sessionId] {
                archiveStore?.archive(session, startedAt: session.createdAt, endedAt: now)
            }
            byID.removeValue(forKey: event.sessionId)
            return nil
        }
        // A permission request the pet can answer always means "waiting".
        let mapped = event.approvalRequestId != nil
            ? AgentState.waiting
            : StateMapper.state(for: event.agentKind, eventName: event.eventName)
        guard let state = mapped else { return nil }

        let pendingApproval: PendingApproval?
        if let requestId = event.approvalRequestId {
            pendingApproval = PendingApproval(
                requestId: requestId, toolName: event.toolName ?? "",
                detail: event.toolDetail ?? "", questions: event.toolQuestions ?? []
            )
        } else if event.eventName == "Notification" {
            // Claude Code also sends this for the prompt that is still open.
            pendingApproval = byID[event.sessionId]?.pendingApproval
        } else {
            pendingApproval = nil
        }

        if var existing = byID[event.sessionId] {
            if existing.state != state { existing.stateSince = now }
            existing.state = state
            existing.updatedAt = now
            if let project = event.project { existing.project = project }
            if let model = event.model { existing.model = model }
            if let program = event.terminalProgram { existing.terminalProgram = program }
            if let tty = event.terminalTTY { existing.terminalTTY = tty }
            if let focusURL = event.terminalFocusURL { existing.terminalFocusURL = focusURL }
            if let name = event.agentName { existing.agentName = name }
            existing.message = event.message
            existing.pendingApproval = pendingApproval
            byID[event.sessionId] = existing
            return existing
        }
        let session = AgentSession(
            id: event.sessionId,
            agentKind: event.agentKind,
            project: event.project,
            state: state,
            message: event.message,
            model: event.model,
            source: .hook,
            updatedAt: now,
            pendingApproval: pendingApproval,
            terminalProgram: event.terminalProgram,
            terminalTTY: event.terminalTTY,
            terminalFocusURL: event.terminalFocusURL,
            agentName: event.agentName
        )
        byID[event.sessionId] = session
        return session
    }

    /// Clears the pending approval for `id` and moves it to `.working`, but
    /// only if `requestId` matches; otherwise a no-op returning `false`.
    @discardableResult
    public func resolveApproval(id: String, requestId: String, now: Date = Date()) -> Bool {
        guard var session = byID[id], session.pendingApproval?.requestId == requestId else { return false }
        session.pendingApproval = nil
        session.state = .working
        session.updatedAt = now
        byID[id] = session
        return true
    }

    /// Drops an unanswered approval, leaving the session waiting: the agent's
    /// own prompt is still open.
    public func expireApproval(requestId: String) {
        for (id, session) in byID where session.pendingApproval?.requestId == requestId {
            byID[id]?.pendingApproval = nil
        }
    }

    /// Demotes stale `done` sessions to `idle`, removes long-idle ones, and
    /// drops active sessions that have gone quiet (agent died without `Stop`).
    public func prune(now: Date) {
        for id in Array(byID.keys) {
            guard let session = byID[id] else { continue }
            let quiet = now.timeIntervalSince(session.updatedAt)
            switch session.state {
            case .done:
                if quiet >= doneToIdleAfter {
                    var s = session
                    s.state = .idle
                    s.updatedAt = now
                    s.stateSince = now
                    byID[id] = s
                }
            case .idle:
                if quiet >= removeIdleAfter {
                    archiveStore?.archive(session, startedAt: session.createdAt, endedAt: now)
                    byID.removeValue(forKey: id)
                }
            case .registered:
                if quiet >= staleRegisteredAfter {
                    archiveStore?.archive(session, startedAt: session.createdAt, endedAt: now)
                    byID.removeValue(forKey: id)
                }
            case .working, .waiting:
                if quiet >= staleActiveAfter {
                    archiveStore?.archive(session, startedAt: session.createdAt, endedAt: now)
                    byID.removeValue(forKey: id)
                }
            }
        }
    }

    public var sessions: [AgentSession] {
        Array(byID.values)
    }

    /// Sessions ordered by attention priority then recency, for display.
    public var sorted: [AgentSession] {
        byID.values.sorted { lhs, rhs in
            let lp = lhs.state.attentionPriority
            let rp = rhs.state.attentionPriority
            if lp != rp { return lp > rp }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    public func session(id: String) -> AgentSession? {
        byID[id]
    }
}

extension AgentState {
    /// Higher means more deserving of the user's attention.
    var attentionPriority: Int {
        switch self {
        case .working: return 4
        case .waiting: return 3
        case .done: return 2
        case .registered: return 1
        case .idle: return 0
        }
    }
}
