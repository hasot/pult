import Foundation
import SwiftUI

/// Память Claude Code по проекту. Claude Code хранит её по пути папки (~/.claude/projects/<путь>/memory), а у worktree Пульта
/// путь другой — поэтому сами модели её не видят. Ищем память по имени репозитория и отдаём в контекст.
enum ProjectMemory {
    /// Папка памяти с MEMORY.md для репозитория: из всех ~/.claude/projects/*<имя репо>/memory — та, где заметок больше.
    static func dir(forRepo repo: String) -> String? {
        let name = (repo as NSString).lastPathComponent
        guard !name.isEmpty else { return nil }
        let base = Paths.home + "/.claude/projects"
        let fm = FileManager.default
        let slugEnd = "-" + name.replacingOccurrences(of: ".", with: "-")
        let dirs = (try? fm.contentsOfDirectory(atPath: base)) ?? []
        return dirs.filter { $0.hasSuffix(slugEnd) }
            .map { base + "/" + $0 + "/memory" }
            .filter { fm.fileExists(atPath: $0 + "/MEMORY.md") }
            .max { ((try? fm.contentsOfDirectory(atPath: $0))?.count ?? 0) < ((try? fm.contentsOfDirectory(atPath: $1))?.count ?? 0) }
    }

    /// Блок для контекста агента: оглавление памяти и где лежат сами заметки.
    static func contextBlock(forRepo repo: String) -> String? {
        guard let d = dir(forRepo: repo), let index = try? String(contentsOfFile: d + "/MEMORY.md", encoding: .utf8) else { return nil }
        return """
        ## Память пользователя по этому проекту
        Заметки лежат в `\(d)/` — оглавление ниже. Перед работой прочитай заметки, которые относятся к задаче (Read по пути), и следуй им.

        \(index.prefix(6000))
        """
    }
}

/// Чем можно сделать ревью: команды и скилы со словом review — проектные, мои, из включённых плагинов.
struct ReviewKit: Identifiable, Hashable {
    var id: String { source + "/" + name }
    let name: String
    let kind: String        // command | skill
    let source: String      // «проект X», «мои», id плагина
    let path: String
    let description: String

    var title: String { (kind == "command" ? "/" : "") + name }
    var sourceTitle: String { source.hasPrefix("проект") ? "команда проекта" : (source == "мои" ? "мой \(kind == "command" ? "команда" : "скил")" : "плагин \(source.split(separator: "@").first ?? "")") }

    /// Скилы-ревью, которые не про код в PR (ревью планов, дизайна, App Store, правил PostHog) — в меню не нужны.
    private static let notCode = ["plan-", "design-review", "devex-review", "app-store", "review-hog", "visual-review", "receiving-code-review", "ios-design", "-and-pr"]

    @MainActor static func kits(_ ext: ExtensionsModel, projectPath: String?) -> [ReviewKit] {
        let projSource = projectPath.map { "проект " + ($0 as NSString).lastPathComponent }
        let list = ext.allComponents.filter { c in
            (c.kind == "command" || c.kind == "skill") && c.name.lowercased().contains("review")
                && !notCode.contains { c.name.contains($0) }
                && (c.source == projSource || c.source == "мои" || (!c.source.hasPrefix("проект") && c.source != "Codex"))
        }
        func rank(_ c: ExtComponent) -> Int { c.source == projSource ? 0 : (c.source == "мои" ? 1 : 2) }
        var seen = Set<String>()
        return list.sorted { (rank($0), $0.kind == "command" ? 0 : 1, $0.name) < (rank($1), $1.kind == "command" ? 0 : 1, $1.name) }
            .filter { seen.insert($0.source + $0.name).inserted }
            .map { ReviewKit(name: $0.name, kind: $0.kind, source: $0.source, path: $0.path, description: $0.description) }
    }
}

extension AppStore {
    /// Отдельный чат «Ревью» в задаче: запускает выбранную команду или скил по ветке/PR. Только чтение — ничего не меняет и не публикует.
    @discardableResult
    func startReview(_ id: Int, kit: ReviewKit, engine: Engine = .claude, model: String = "") -> String? {
        guard let t = task(id) else { return nil }
        let th = addThread(id, engine: engine, model: model)
        renameThread(id, th, "Ревью · \(kit.title)")
        let base = t.baseRef.isEmpty ? "origin/main" : String(t.baseRef.prefix(12))
        let target = t.pr.map { "PR #\($0.number) (\($0.url)), ветка \(t.branch)" } ?? "ветка \(t.branch) относительно \(base)"
        let how: String = kit.kind == "command"
            ? "Выполни команду `\(kit.title)` (\(kit.sourceTitle)): её инструкция — в `\(kit.path)`, прочитай и следуй ей полностью, включая агентов и спецификации, на которые она ссылается."
            : "Используй скил `\(kit.name)` (\(kit.sourceTitle), `\(kit.path)`) — следуй ему полностью."
        let text = """
        Сделай ревью: \(target).
        \(how)
        Изменения: `git diff \(base)...HEAD` в этом worktree\(t.pr != nil ? " (и `gh pr view`/`gh pr diff` для описания и комментариев PR)" : "").

        Это только ревью: ничего не меняй в коде, не коммить, не пушь, не пиши комментарии в GitHub, Linear или Slack.
        Учти мою память по проекту (путь — в контексте задачи). Отчёт на русском: сначала вердикт (можно мёржить / нужны правки), потом замечания по важности — файл:строка, что не так, как исправить.
        """
        chat(id, text: text, engine: engine, model: model, thread: th)
        return th
    }
}

/// Кнопка «Сделать ревью» с выбором команды или скила.
struct ReviewButton: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var ext: ExtensionsModel
    let task: TaskItem
    var onThread: (String) -> Void

    var body: some View {
        let kits = ReviewKit.kits(ext, projectPath: store.project(task.projectId)?.path)
        Group {
            if let first = kits.first {
                Menu {
                    ForEach(kits) { k in
                        Button("\(k.title) — \(k.sourceTitle)") { if let th = store.startReview(task.id, kit: k) { onThread(th) } }
                    }
                } label: {
                    Label("Сделать ревью · \(first.title)", systemImage: "checkmark.seal")
                } primaryAction: {
                    if let th = store.startReview(task.id, kit: first) { onThread(th) }
                }
                .menuStyle(.borderedButton).controlSize(.small).fixedSize()
                .help("Отдельный чат в этой задаче: \(first.title) по ветке\(task.pr != nil ? " и PR" : ""), с твоей памятью по проекту. Ничего не меняет и не публикует. Стрелка — выбрать другую команду или скил.")
            } else if ext.plugins.isEmpty {
                Text("ищу команды ревью…").font(.system(size: 11)).foregroundStyle(Palette.faint)
            }
        }
        .task { if ext.plugins.isEmpty { await ext.load(projects: store.projects) } }
    }
}
