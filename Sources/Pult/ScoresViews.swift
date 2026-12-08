import SwiftUI

/// Секция «Оценки» в правой панели задачи: оценка слепого судьи на каждый шаг модели и моя поправка.
struct TaskScoresPanel: View {
    @EnvironmentObject var store: AppStore
    let task: TaskItem
    @State private var open: UUID?

    var body: some View {
        let scores = (task.scores ?? []).sorted { $0.ts < $1.ts }
        let left = store.unjudgedSteps(task.id).count
        VStack(alignment: .leading, spacing: 8) {
            if scores.isEmpty {
                Text(left == 0 ? "Шагов для оценки пока нет — судья оценит работу моделей, когда задача закончится."
                               : "Судья оценит шаги моделей, когда задача закончится, — или сейчас по кнопке.")
                    .font(.system(size: 12)).foregroundStyle(Palette.muted)
            } else {
                summary(scores)
            }
            ForEach(scores) { s in row(s) }
            HStack(spacing: 8) {
                if store.judgingNow == task.id {
                    ProgressView().controlSize(.small)
                    Text("Судья проверяет \(left) шаг(ов)…").font(.system(size: 11)).foregroundStyle(Palette.muted)
                } else if store.judgeQueue.contains(task.id) {
                    Text("В очереди судьи").font(.system(size: 11)).foregroundStyle(Palette.muted)
                } else if left > 0 {
                    Button(scores.isEmpty ? "Оценить \(left) шаг(ов)" : "Оценить новые (\(left))") { store.enqueueJudge(task.id, force: true) }
                        .controlSize(.small)
                        .disabled(task.status == .running || store.chatBusy(task.id))
                        .help(task.status == .running || store.chatBusy(task.id) ? "Модель ещё работает — оценю, когда закончит" : "Слепой судья другого семейства проверит шаги по коду")
                }
            }
            if let e = task.judgeError {
                Text("Судья не смог: \(e)").font(.system(size: 11)).foregroundStyle(Palette.danger).lineLimit(3).textSelection(.enabled)
            }
        }
    }

    /// Средняя по каждой модели в этой задаче.
    private func summary(_ scores: [StepScore]) -> some View {
        let by = Dictionary(grouping: scores, by: \.engine).sorted { $0.key < $1.key }
        return HStack(spacing: 8) {
            ForEach(by, id: \.key) { k, v in
                if let e = Engine(rawValue: k) {
                    HStack(spacing: 4) {
                        EngineBadge(engine: e, label: e.title)
                        Text(String(format: "%.1f", v.map(\.value).reduce(0, +) / Double(v.count)))
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(scoreColor(v.map(\.value).reduce(0, +) / Double(v.count)))
                    }
                }
            }
        }
    }

    private func row(_ s: StepScore) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(String(format: "%.1f", s.value)).font(.system(size: 13, weight: .bold)).foregroundStyle(scoreColor(s.value))
                    .frame(width: 28, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.label).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Text("\(Engine(rawValue: s.engine)?.title ?? s.engine) · \(s.kind)\(s.mine != nil ? " · моя оценка (судья \(String(format: "%.1f", s.judgeValue)))" : "")")
                        .font(.system(size: 10.5)).foregroundStyle(Palette.faint).lineLimit(1)
                }
                Spacer(minLength: 4)
                Menu {
                    ForEach(1...5, id: \.self) { v in Button("\(v)") { store.setMyScore(task.id, event: s.eventId, v) } }
                    if s.mine != nil { Divider(); Button("Убрать мою — вернуть судью") { store.setMyScore(task.id, event: s.eventId, nil) } }
                } label: { Image(systemName: "hand.thumbsup").font(.system(size: 11)) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Моя оценка 1–5 — главнее судьи")
            }
            if open == s.eventId {
                Text(zip(StepScore.criteria, s.criteriaValues).map { "\($0) \($1)" }.joined(separator: " · "))
                    .font(.system(size: 10.5)).foregroundStyle(Palette.muted)
                Text(s.why).font(.system(size: 11.5)).foregroundStyle(Palette.text).textSelection(.enabled)
                ForEach(s.checked ?? [], id: \.self) { c in
                    Label(c, systemImage: c.contains("неверно") ? "xmark.circle" : (c.contains("не могу") ? "questionmark.circle" : "checkmark.circle"))
                        .font(.system(size: 11)).foregroundStyle(Palette.muted).textSelection(.enabled)
                }
                Text("Судья: \(s.judge)").font(.system(size: 10.5)).foregroundStyle(Palette.faint)
            } else if !s.why.isEmpty {
                Text(s.why).font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(2)
            }
        }
        .padding(8).background(Palette.panel, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { open = open == s.eventId ? nil : s.eventId }
    }
}

/// 1 задача, 2 задачи, 5 задач.
func tasksWord(_ n: Int) -> String {
    let d = n % 10, h = n % 100
    return d == 1 && h != 11 ? "задача" : ((2...4).contains(d) && !(12...14).contains(h) ? "задачи" : "задач")
}

func scoreColor(_ v: Double) -> Color { v >= 4 ? Palette.done : (v >= 3 ? Palette.waiting : Palette.danger) }

/// «Рейтинг моделей» на главной: какая модель лучше справляется — по типу шага, за период.
struct RatingSection: View {
    @EnvironmentObject var store: AppStore
    /// Открыть экран «Рейтинг моделей».
    var open: (() -> Void)? = nil
    @AppStorage(AppStore.autoJudgeKey) private var autoJudge = true
    @State private var days = 30

    var body: some View {
        let since = days == 0 ? nil : Date().addingTimeInterval(-Double(days) * 86400)
        let total = store.ratingRows(since: since)
        let byKind = store.ratingRows(byModel: true, byKind: true, since: since)
        let unjudged = store.unjudgedTaskCount
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                SectionTitle(text: "Рейтинг моделей")
                if let open { Button("Графики и настройки →", action: open).buttonStyle(.link).font(.system(size: 11)) }
                Picker("", selection: $days) {
                    Text("7 дней").tag(7); Text("30 дней").tag(30); Text("всё время").tag(0)
                }.pickerStyle(.segmented).fixedSize().controlSize(.small)
                Spacer()
                Toggle("Оценивать после задачи", isOn: $autoJudge).toggleStyle(.switch).controlSize(.mini).font(.system(size: 11))
                    .help("Когда задача закончена, слепой судья другого семейства проверяет шаги моделей и ставит оценки")
                if let now = store.judgingNow {
                    ProgressView().controlSize(.small)
                    Text("судья: #\(now)\(store.judgeQueue.isEmpty ? "" : ", в очереди \(store.judgeQueue.count)")").font(.system(size: 11)).foregroundStyle(Palette.muted)
                    if !store.judgeQueue.isEmpty { Button("Стоп очередь") { store.stopJudgeQueue() }.controlSize(.small) }
                } else if unjudged > 0 {
                    Button("Оценить старые задачи (\(unjudged))") { store.enqueueAllUnjudged() }.controlSize(.small)
                        .help("Судья пройдёт по задачам по одной, от свежих к старым. Это расход токенов подписок Claude и Codex.")
                }
            }
            if total.isEmpty {
                Text("Оценок пока нет. Судья оценивает шаги моделей, когда задача закончена; старые задачи — кнопкой справа. Полная таблица — в Обсидиане: «Рейтинг моделей».")
                    .font(.system(size: 12)).foregroundStyle(Palette.faint)
            }
            ForEach(total) { r in
                if let e = Engine(rawValue: r.engine) {
                    HStack(spacing: 14) {
                        Text(String(format: "%.1f", r.avg)).font(.system(size: 17, weight: .bold)).foregroundStyle(scoreColor(r.avg)).frame(width: 40, alignment: .leading)
                        EngineBadge(engine: e, label: e.title).frame(width: 110, alignment: .leading)
                        ForEach(["работа", "проверка", "итог"], id: \.self) { k in
                            let rows = byKind.filter { $0.engine == r.engine && $0.kind == k }
                            let n = rows.reduce(0) { $0 + $1.n }
                            Text(n == 0 ? "\(k) —" : "\(k) \(String(format: "%.1f", rows.reduce(0) { $0 + $1.sum } / Double(n))) (\(n))")
                                .frame(width: 120, alignment: .leading).foregroundStyle(n == 0 ? Palette.faint : Palette.text)
                        }
                        Text("\(r.tasks.count) \(tasksWord(r.tasks.count))\(r.mine > 0 ? " · моих оценок \(r.mine)" : "")").foregroundStyle(Palette.muted)
                        Spacer()
                    }.font(.system(size: 12))
                    .padding(10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 8))
                    .help(byKind.filter { $0.engine == r.engine }.map { "\($0.kind) · \(ModelCatalog.label(e, $0.model)): \(String(format: "%.1f", $0.avg)) (\($0.n))" }.joined(separator: "\n"))
                }
            }
        }
    }
}
