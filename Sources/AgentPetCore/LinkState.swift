import Foundation

/// One-time state for the web sign-in hand-off (`agentpet://link`).
///
/// The app makes a random state when it opens `/link-app`, the site echoes it
/// back in the deep link, and the app adopts the token only when the state
/// matches the pending one and has not expired. Any web page can open
/// `agentpet://link`, so a link without the right state is ignored. This guards
/// against pages, not against processes running as the same user.
public struct LinkState: Codable, Equatable {
    public let value: String
    public let issuedAt: Date

    public static let lifetime: TimeInterval = 15 * 60

    public init(value: String, issuedAt: Date) {
        self.value = value
        self.issuedAt = issuedAt
    }

    /// A fresh state: 32 random bytes as lowercase hex.
    public static func make(now: Date = Date()) -> LinkState {
        var bytes = [UInt8](repeating: 0, count: 32)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return LinkState(value: bytes.map { String(format: "%02x", $0) }.joined(), issuedAt: now)
    }

    /// True only when `received` equals this pending state and it is still
    /// within `lifetime`. Fails closed on an empty or mismatched value and on a
    /// clock that moved backwards.
    public func accepts(_ received: String?, now: Date = Date()) -> Bool {
        guard let received, !received.isEmpty, received.utf8.count == value.utf8.count else { return false }
        let age = now.timeIntervalSince(issuedAt)
        guard age >= 0, age <= Self.lifetime else { return false }
        // Constant-time compare.
        var diff: UInt8 = 0
        for (a, b) in zip(received.utf8, value.utf8) { diff |= a ^ b }
        return diff == 0
    }
}

/// Keeps the one pending `LinkState` (UserDefaults in the app, so it survives
/// a relaunch while the browser is open).
public struct LinkStateStore {
    public static let defaultsKey = "agentpet.care.linkState"
    private let load: () -> Data?
    private let save: (Data?) -> Void

    public init(load: @escaping () -> Data?, save: @escaping (Data?) -> Void) {
        self.load = load
        self.save = save
    }

    public init(defaults: UserDefaults = .standard, key: String = LinkStateStore.defaultsKey) {
        self.init(load: { defaults.data(forKey: key) },
                  save: { data in
                      if let data { defaults.set(data, forKey: key) } else { defaults.removeObject(forKey: key) }
                  })
    }

    /// Makes and stores a fresh state, replacing any pending one.
    public func issue(now: Date = Date()) -> LinkState {
        let state = LinkState.make(now: now)
        save(try? JSONEncoder().encode(state))
        return state
    }

    /// True and clears the pending state when `received` matches it. A wrong,
    /// missing or expired value returns false and leaves the pending state, so a
    /// stray link can't cancel a sign-in in progress.
    public func consume(_ received: String?, now: Date = Date()) -> Bool {
        guard let data = load(),
              let pending = try? JSONDecoder().decode(LinkState.self, from: data),
              pending.accepts(received, now: now) else { return false }
        save(nil)
        return true
    }
}
