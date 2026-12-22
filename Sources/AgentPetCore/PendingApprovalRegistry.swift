import Foundation

/// The user's decision on a permission request, written back to the CLI hook.
public enum ApprovalDecision: String, Codable, Sendable {
    case allow, deny
    /// Nobody decided: the hook stays silent and the agent's own prompt decides.
    case undecided = "none"
}

public struct ApprovalReply: Codable, Sendable, Equatable {
    public let decision: ApprovalDecision
    /// Chosen option labels per question text, for `AskUserQuestion`.
    public let answers: [String: [String]]?

    public init(_ decision: ApprovalDecision, answers: [String: [String]]? = nil) {
        self.decision = decision
        self.answers = answers
    }
}

/// Tracks CLI hook connections (file descriptors) awaiting an approval
/// decision, keyed by request id, and writes the decision back when resolved.
public final class PendingApprovalRegistry: @unchecked Sendable {
    public static let shared = PendingApprovalRegistry()

    private let queue = DispatchQueue(label: "com.agentpet.pendingApprovalRegistry")
    private var fds: [String: Int32] = [:]

    /// Called on a private queue when nobody answered in time, so the UI can
    /// take the buttons away. Set once at launch, before any request arrives.
    public var onTimeout: (@Sendable (String) -> Void)?

    public init() {}

    /// Auto-resolves to `.undecided` after `timeout`, kept shorter than the CLI's
    /// read timeout so the reply lands while the peer is still reading.
    public func register(requestId: String, fd: Int32, timeout: TimeInterval = ApprovalTimeouts.daemon) {
        // SO_NOSIGPIPE: a write after the CLI died must not SIGPIPE the daemon.
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        queue.async { self.fds[requestId] = fd }
        queue.asyncAfter(deadline: .now() + timeout) { [self] in
            if _resolveLocked(requestId: requestId, reply: ApprovalReply(.undecided)) { onTimeout?(requestId) }
        }
    }

    /// Writes the decision to the registered fd and closes it. Returns
    /// `false` (no-op) if `requestId` isn't registered (already resolved).
    @discardableResult
    public func resolve(requestId: String, reply: ApprovalReply) -> Bool {
        queue.sync { _resolveLocked(requestId: requestId, reply: reply) }
    }

    // Must only be called on `queue`.
    @discardableResult
    private func _resolveLocked(requestId: String, reply: ApprovalReply) -> Bool {
        guard let fd = fds.removeValue(forKey: requestId) else { return false }
        if var data = try? EventCoding.encoder.encode(reply) {
            data.append(0x0A)
            _ = EventSender.writeAll(data, fd: fd)
        }
        close(fd)
        return true
    }
}
