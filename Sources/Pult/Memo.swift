import Foundation

/// Кэш для вычислений, которые зовутся из body (разбор Markdown, ширины колонок, регулярки по тексту):
/// пересчёт — только для нового ключа. Переполнился — очищается целиком: проще LRU, а горячие значения
/// тут же наберутся заново.
final class TextCache<Value>: @unchecked Sendable {
    private var store: [String: Value] = [:]
    private let limit: Int
    private let lock = NSLock()

    init(limit: Int) { self.limit = limit }

    func get(_ key: String, _ make: () -> Value) -> Value {
        if let v = lock.withLock({ store[key] }) { return v }
        let v = make()
        lock.withLock {
            if store.count >= limit { store.removeAll(keepingCapacity: true) }
            store[key] = v
        }
        return v
    }
}

/// Значение, посчитанное для одного ключа (например, «лента из N событий»): тот же ключ — то же значение.
final class KeyedMemo<Key: Hashable, Value>: @unchecked Sendable {
    private var store: [Key: (stamp: String, value: Value)] = [:]
    private let lock = NSLock()

    func get(_ key: Key, stamp: String, _ make: () -> Value) -> Value {
        if let c = lock.withLock({ store[key] }), c.stamp == stamp { return c.value }
        let v = make()
        lock.withLock { store[key] = (stamp, v) }
        return v
    }
}
