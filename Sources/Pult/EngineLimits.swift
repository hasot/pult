import Foundation

/// Движок упёрся в лимит подписки или кредитов. Codex отвечает ошибкой «out of credits» (usageLimitExceeded),
/// Gemini — обычным ответом «⚠ Quota pool exhausted… Resets in 145h48m», Claude Code — «You've hit your limit».
struct EngineLimitHit: LocalizedError {
    let engine: Engine
    let message: String
    let until: Date?
    var errorDescription: String? { "\(engine.title) упёрся в лимит: \(message)" }

    /// Без обещанного времени сброса движок не зовём час: потом одна быстрая попытка и, если лимита всё ещё нет, снова мимо.
    static let defaultCooldown: TimeInterval = 3600

    /// Ошибка ACP или ответ модели про исчерпанный лимит. Ответ проверяю только короткий и только по точным фразам —
    /// длинный ответ, где модель рассуждает о квотах, лимитом не считается.
    static func detect(_ engine: Engine, _ text: String, reply: Bool = false) -> EngineLimitHit? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let l = t.lowercased()
        let sure = ["out of credits", "usagelimitexceeded", "quota pool exhausted", "hit your limit", "usage limit reached",
                    "credit balance is too low", "insufficient_quota", "resource_exhausted"]
        let loose = ["rate limit", "rate_limit", "quota exceeded", "exceeded your current quota", "429"]
        guard reply ? t.count < 400 && sure.contains(where: l.contains) : (sure + loose).contains(where: l.contains) else { return nil }
        return EngineLimitHit(engine: engine, message: String(t.prefix(300)), until: resetDate(t))
    }

    /// «Resets in 145h48m28s» → дата сброса.
    static func resetDate(_ t: String) -> Date? {
        guard let r = t.range(of: #"[Rr]esets? in (\d+h)?\s*(\d+m)?"#, options: .regularExpression) else { return nil }
        let s = String(t[r])
        func n(_ unit: String) -> Double {
            guard let u = s.range(of: #"\d+"# + unit, options: .regularExpression) else { return 0 }
            return Double(s[u].dropLast()) ?? 0
        }
        let secs = n("h") * 3600 + n("m") * 60
        return secs > 0 ? Date().addingTimeInterval(secs) : nil
    }

    static var file: URL { Paths.support.appendingPathComponent("limits.json") }

    static func load() -> [String: Date] {
        guard let d = try? Data(contentsOf: file) else { return [:] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return ((try? dec.decode([String: Date].self, from: d)) ?? [:]).filter { $0.value > Date() }
    }
}

extension AppStore {
    /// До какого времени движок без лимита; nil — можно звать.
    func limitedUntil(_ e: Engine) -> Date? {
        guard let d = engineLimits[e.rawValue], d > Date() else { return nil }
        return d
    }

    func markLimited(_ hit: EngineLimitHit) {
        engineLimits[hit.engine.rawValue] = hit.until ?? Date().addingTimeInterval(EngineLimitHit.defaultCooldown)
        saveLimits()
    }

    func clearLimit(_ e: Engine) {
        engineLimits[e.rawValue] = nil
        saveLimits()
    }

    /// Кем заменить движок без лимита: Claude Code, потом Codex, потом Gemini — первый, у кого лимит есть.
    func fallbackEngine(for e: Engine) -> Engine? {
        [Engine.claude, .codex, .gemini].first { $0 != e && limitedUntil($0) == nil }
    }

    private func saveLimits() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(engineLimits.filter { $0.value > Date() }) { try? d.write(to: EngineLimitHit.file, options: .atomic) }
    }
}
