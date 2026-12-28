// the keys reawm took for a shortcut. their release is taken too, so no app sees half a press
public struct TakenKeys {
    private var keys: Set<Int64> = []

    public init() {}

    public mutating func down(_ k: Int64, take: Bool) -> Bool {
        // a press that's let through ends an earlier take of the same key: its release went
        // by unseen (macOS had the tap switched off), and this press must get its own
        if take { keys.insert(k) } else { keys.remove(k) }
        return take
    }

    public mutating func up(_ k: Int64) -> Bool { keys.remove(k) != nil }
}
