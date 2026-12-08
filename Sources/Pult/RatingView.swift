import SwiftUI
import Charts

/// Экран «Рейтинг моделей»: какая модель лучше — с погрешностью, в динамике, по критериям, попарно,
/// по объективным сигналам (ревью, PR) и насколько судье можно верить. Сверху — чем считать среднее.
struct RatingView: View {
    @Binding var openTask: Int?
    var body: some View {
        ScrollView { RatingContent(openTask: $openTask).padding(24) }
            .background(Palette.bg)
    }
}

struct RatingContent: View {
    @EnvironmentObject var store: AppStore
    @Binding var openTask: Int?
    @AppStorage(AppStore.autoJudgeKey) private var autoJudge = true
    @State private var f = RatingFilter()

    var body: some View {
        let steps = store.ratedSteps(f)
        let board = store.leaderboard(steps)
        let keys = board.map(\.key).sorted()
        VStack(alignment: .leading, spacing: 18) {
            header
            controls
            if steps.isEmpty {
                Text(f.source == .mine ? "Твоих оценок за этот период нет — поставь их в панели задачи (👍 у шага)."
                                       : "Оценок за этот период нет. Судья оценивает каждую задачу, когда она закончена, и чаты, которые молчат 20 минут.")
                    .font(.system(size: 13)).foregroundStyle(Palette.faint)
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
            } else {
                leaders(board)
                HStack(alignment: .top, spacing: 16) {
                    card("Динамика", hint: f.days > 0 && f.days <= 14 ? "средняя по дням" : "средняя по неделям") { trendChart(steps, keys) }
                    card("По критериям", hint: "оценка судьи 1–5") { criteriaChart(steps, keys) }
                }
            }
            pairs(steps)
            HStack(alignment: .top, spacing: 16) {
                outcomes
                agreement(steps)
            }
            recent(steps)
        }
        .onAppear { store.backfillOutcomes() }
    }

    // MARK: - Шапка и настройки

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Рейтинг моделей").font(.system(size: 22, weight: .bold))
                Text("Слепой судья другого семейства оценивает каждый шаг по рубрике council; твоя оценка главнее. Плюс сигналы без судьи: ревью этапов и PR.")
                    .font(.system(size: 12)).foregroundStyle(Palette.muted)
            }
            Spacer()
            Toggle("Оценивать после задачи", isOn: $autoJudge).toggleStyle(.switch).controlSize(.mini).font(.system(size: 11))
            if let now = store.judgingNow {
                ProgressView().controlSize(.small)
                Text("судья: #\(now)\(store.judgeQueue.isEmpty ? "" : ", в очереди \(store.judgeQueue.count)")").font(.system(size: 11)).foregroundStyle(Palette.muted)
                if !store.judgeQueue.isEmpty { Button("Стоп очередь") { store.stopJudgeQueue() }.controlSize(.small) }
            } else if store.unjudgedTaskCount > 0 {
                Button("Оценить старые задачи (\(store.unjudgedTaskCount))") { store.enqueueAllUnjudged() }.controlSize(.small)
                    .help("Судья пройдёт по задачам по одной, от свежих к старым. Это расход токенов подписок.")
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {
                labeled("Период") {
                    Picker("", selection: $f.days) {
                        Text("7 дней").tag(7); Text("30 дней").tag(30); Text("90 дней").tag(90); Text("всё").tag(0)
                    }.pickerStyle(.segmented).fixedSize()
                }
                labeled("Шаги") {
                    Picker("", selection: $f.kind) {
                        Text("все").tag(""); Text("работа").tag("работа"); Text("проверка").tag("проверка"); Text("итог").tag("итог")
                    }.pickerStyle(.segmented).fixedSize()
                }
                labeled("Чья оценка") {
                    Picker("", selection: $f.source) {
                        ForEach(ScoreSource.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).fixedSize()
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 18) {
                labeled("Проект") {
                    Picker("", selection: $f.project) {
                        Text("все проекты").tag(UUID?.none)
                        ForEach(store.projects) { p in Text(p.name).tag(UUID?.some(p.id)) }
                    }.fixedSize()
                }
                labeled("Критерии в средней") {
                    HStack(spacing: 4) {
                        ForEach(StepScore.criteria.indices, id: \.self) { i in
                            let on = f.criteria.contains(i)
                            Button(StepScore.criteria[i]) {
                                if on { if f.criteria.count > 1 { f.criteria.remove(i) } } else { f.criteria.insert(i) }
                            }
                            .buttonStyle(.plain).font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .foregroundStyle(on ? Palette.text : Palette.faint)
                            .background(on ? Palette.card : Color.clear, in: Capsule())
                            .overlay(Capsule().stroke(on ? Palette.border : Palette.border.opacity(0.5)))
                        }
                    }
                }
                Toggle("по моделям", isOn: $f.byModel).toggleStyle(.checkbox).font(.system(size: 12))
                    .help("Разделить движок на конкретные модели: Opus и Sonnet, разные версии GPT")
                Toggle("с «тремя мнениями»", isOn: $f.withThree).toggleStyle(.checkbox).font(.system(size: 12))
                    .help("Учитывать оценки, которые участники «трёх мнений» ставят друг другу")
                Spacer(minLength: 0)
            }
        }
        .controlSize(.small)
        .padding(12).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
    }

    private func labeled<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Palette.faint)
            c()
        }
    }

    private func card<C: View>(_ title: String, hint: String = "", @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                SectionTitle(text: title)
                if !hint.isEmpty { Text(hint).font(.system(size: 11)).foregroundStyle(Palette.faint) }
                Spacer()
            }
            c()
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Цвета и подписи

    private func title(_ key: String) -> String {
        let p = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard let e = Engine(rawValue: p.first ?? "") else { return key }
        return p.count > 1 ? e.title + " · " + ModelCatalog.label(e, p[1]) : e.title
    }

    /// Цвет движка; несколько моделей одного движка — тот же цвет светлее.
    private func color(_ key: String, among keys: [String]) -> Color {
        let engine = String(key.split(separator: "|").first ?? "")
        let base = Engine(rawValue: engine)?.color ?? Palette.muted
        let same = keys.filter { $0.split(separator: "|").first.map(String.init) == engine }
        let i = same.firstIndex(of: key) ?? 0
        return base.opacity([1, 0.62, 0.4, 0.28][min(i, 3)])
    }

    private func f1(_ v: Double) -> String { String(format: "%.1f", v) }

    // MARK: - Лидеры

    private func leaders(_ board: [LeaderRow]) -> some View {
        let keys = board.map(\.key).sorted()
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(board) { r in
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(f1(r.avg)).font(.system(size: 26, weight: .bold)).foregroundStyle(scoreColor(r.avg)).monospacedDigit()
                        Text(r.n > 1 ? "± \(f1(r.ci))" : "1 оценка").font(.system(size: 10.5)).foregroundStyle(Palette.faint).monospacedDigit()
                    }.frame(width: 64, alignment: .leading)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Circle().fill(color(r.key, among: keys)).frame(width: 8, height: 8)
                            Text(title(r.key)).font(.system(size: 14, weight: .semibold))
                            Text("\(r.n) \(AppStore.stepsWord(r.n)) · \(r.tasks.count) \(tasksWord(r.tasks.count))\(r.mine > 0 ? " · моих \(r.mine)" : "")")
                                .font(.system(size: 11.5)).foregroundStyle(Palette.muted)
                        }
                        scaleBar(avg: r.avg, ci: r.ci, color: color(r.key, among: keys))
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 14) {
                        ForEach(["работа", "проверка", "итог"], id: \.self) { k in
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(k).font(.system(size: 10.5)).foregroundStyle(Palette.faint)
                                if let (v, n) = r.kindAvg(k) {
                                    Text("\(f1(v))").font(.system(size: 14, weight: .semibold)).foregroundStyle(scoreColor(v)).monospacedDigit()
                                    Text("\(n)").font(.system(size: 10)).foregroundStyle(Palette.faint)
                                } else {
                                    Text("—").font(.system(size: 14)).foregroundStyle(Palette.faint)
                                    Text(" ").font(.system(size: 10))
                                }
                            }.frame(width: 62, alignment: .trailing)
                        }
                    }
                }
                .padding(12).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
            }
            if board.count >= 2, board[0].n > 1, board[1].n > 1, board[0].avg - board[0].ci < board[1].avg + board[1].ci {
                Label("\(title(board[0].key)) и \(title(board[1].key)) пока в пределах погрешности — разница может быть случайной, нужно больше оценок.",
                      systemImage: "info.circle")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.muted)
            }
        }
    }

    /// Шкала 1–5: точка — средняя, полоса — 95%-й интервал.
    private func scaleBar(avg: Double, ci: Double, color: Color) -> some View {
        GeometryReader { g in
            let w = g.size.width
            let x = { (v: Double) in CGFloat((min(5, max(1, v)) - 1) / 4) * w }
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.card).frame(height: 6)
                ForEach([2.0, 3.0, 4.0], id: \.self) { t in Rectangle().fill(Palette.border).frame(width: 1, height: 10).offset(x: x(t)) }
                Capsule().fill(color.opacity(0.35)).frame(width: max(4, x(avg + ci) - x(avg - ci)), height: 6).offset(x: x(avg - ci))
                Circle().fill(color).frame(width: 11, height: 11).offset(x: x(avg) - 5.5)
            }.frame(height: 12)
        }
        .frame(maxWidth: 420, minHeight: 12, maxHeight: 12)
    }

    // MARK: - Графики

    private func trendChart(_ steps: [RatedStep], _ keys: [String]) -> some View {
        let pts = store.trend(steps, days: f.days)
        return Group {
            if Set(pts.map(\.date)).count < 2 {
                Text("Динамика появится, когда оценки накопятся хотя бы за два \(f.days > 0 && f.days <= 14 ? "дня" : "недели").")
                    .font(.system(size: 12)).foregroundStyle(Palette.faint).frame(height: 200, alignment: .center).frame(maxWidth: .infinity)
            } else {
                Chart(pts) { p in
                    LineMark(x: .value("Когда", p.date), y: .value("Оценка", p.avg))
                        .foregroundStyle(by: .value("Модель", title(p.key)))
                        .interpolationMethod(.monotone)
                    PointMark(x: .value("Когда", p.date), y: .value("Оценка", p.avg))
                        .foregroundStyle(by: .value("Модель", title(p.key)))
                        .symbolSize(Double(min(120, 20 + p.n * 8)))
                }
                .chartForegroundStyleScale(domain: keys.map(title), range: keys.map { color($0, among: keys) })
                .chartYScale(domain: 1...5)
                .chartYAxis { AxisMarks(values: [1, 2, 3, 4, 5]) }
                .chartLegend(position: .bottom, alignment: .leading)
                .frame(height: 220)
            }
        }
    }

    private func criteriaChart(_ steps: [RatedStep], _ keys: [String]) -> some View {
        let pts = store.criteriaAverages(steps)
        return Chart(pts) { p in
            BarMark(x: .value("Критерий", p.criterion), y: .value("Оценка", p.avg))
                .foregroundStyle(by: .value("Модель", title(p.key)))
                .position(by: .value("Модель", title(p.key)))
                .cornerRadius(3)
        }
        .chartForegroundStyleScale(domain: keys.map(title), range: keys.map { color($0, among: keys) })
        .chartYScale(domain: 0...5)
        .chartYAxis { AxisMarks(values: [1, 2, 3, 4, 5]) }
        .chartLegend(position: .bottom, alignment: .leading)
        .frame(height: 220)
    }

    // MARK: - Попарно

    private func pairs(_ steps: [RatedStep]) -> some View {
        let rows = store.pairRatings(steps)
        let runs = store.threeOpinionPairs(steps).count
        let keys = rows.map(\.key).sorted()
        return card("Попарно — «три мнения»", hint: runs == 0 ? "" : "\(runs) прогонов · Брэдли — Терри, шкала Эло: средняя модель = 1000") {
            if rows.isEmpty {
                Text("Здесь модели сравниваются напрямую: в «трёх мнениях» все отвечают на один вопрос, и чей ответ оценён выше — тот выиграл пару. Пока прогонов нет.")
                    .font(.system(size: 12)).foregroundStyle(Palette.faint)
            } else {
                HStack(alignment: .top, spacing: 20) {
                    Chart(rows) { r in
                        RuleMark(xStart: .value("от", r.low), xEnd: .value("до", r.high), y: .value("Модель", title(r.key)))
                            .lineStyle(StrokeStyle(lineWidth: 4, lineCap: .round))
                            .foregroundStyle(color(r.key, among: keys).opacity(0.4))
                        PointMark(x: .value("Эло", r.elo), y: .value("Модель", title(r.key)))
                            .foregroundStyle(color(r.key, among: keys)).symbolSize(110)
                        RuleMark(x: .value("средняя", 1000)).foregroundStyle(Palette.border).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                    .chartXScale(domain: .automatic(includesZero: false))
                    .frame(height: CGFloat(rows.count) * 44 + 30)
                    Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 6) {
                        GridRow {
                            Text("").gridColumnAlignment(.leading)
                            Text("Эло"); Text("95%"); Text("побед"); Text("ничьих"); Text("поражений")
                        }.font(.system(size: 10.5, weight: .medium)).foregroundStyle(Palette.faint)
                        ForEach(rows) { r in
                            GridRow {
                                Text(title(r.key)).font(.system(size: 12, weight: .medium))
                                Text("\(Int(r.elo.rounded()))").font(.system(size: 12, weight: .semibold))
                                Text("\(Int(r.low.rounded()))–\(Int(r.high.rounded()))").foregroundStyle(Palette.muted)
                                Text("\(r.wins)").foregroundStyle(Palette.done)
                                Text("\(r.ties)").foregroundStyle(Palette.muted)
                                Text("\(r.losses)").foregroundStyle(Palette.danger)
                            }.font(.system(size: 12)).monospacedDigit()
                        }
                    }.fixedSize()
                }
            }
        }
    }

    // MARK: - Сигналы без судьи

    private var outcomes: some View {
        let rows = store.outcomeRows(f)
        return card("Без судьи: ревью и PR", hint: "по автору работы") {
            if rows.isEmpty {
                Text("Появится, когда закончатся задачи с этапами ревью или с PR.").font(.system(size: 12)).foregroundStyle(Palette.faint)
            } else {
                Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 7) {
                    GridRow {
                        Text("").gridColumnAlignment(.leading)
                        Text("ревью"); Text("с 1-го раза"); Text("раундов"); Text("спор тебе"); Text("PR смёржен"); Text("закрыт")
                    }.font(.system(size: 10.5, weight: .medium)).foregroundStyle(Palette.faint)
                    ForEach(rows) { r in
                        GridRow {
                            Text(title(r.key)).font(.system(size: 12, weight: .medium))
                            Text("\(r.reviews)")
                            Text(r.reviews == 0 ? "—" : "\(Int((Double(r.firstPass) / Double(r.reviews) * 100).rounded()))%")
                                .foregroundStyle(r.reviews == 0 ? Palette.faint : scoreColor(1 + 4 * Double(r.firstPass) / Double(r.reviews)))
                            Text(r.reviews == 0 ? "—" : f1(Double(r.rounds) / Double(r.reviews)))
                            Text("\(r.escalated)").foregroundStyle(r.escalated > 0 ? Palette.waiting : Palette.faint)
                            Text("\(r.prMerged)").foregroundStyle(r.prMerged > 0 ? Palette.done : Palette.faint)
                            Text("\(r.prClosed)").foregroundStyle(r.prClosed > 0 ? Palette.danger : Palette.faint)
                        }.font(.system(size: 12)).monospacedDigit()
                    }
                }.fixedSize()
                Text("«С 1-го раза» — проверяющий принял этап без возражений. «Спор тебе» — не сошлись за все раунды. PR засчитывается модели, сделавшей больше всего работы в задаче.")
                    .font(.system(size: 11)).foregroundStyle(Palette.faint).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func agreement(_ steps: [RatedStep]) -> some View {
        var all = f
        all.source = .mineFirst
        let rows = store.judgeAgreement(store.ratedSteps(all))
        return card("Судья против тебя", hint: "можно ли верить баллам") {
            if rows.isEmpty {
                Text("Поставь свои оценки хотя бы 5–10 шагам (👍 у шага в панели задачи) — тут будет видно, насколько судья с тобой совпадает.")
                    .font(.system(size: 12)).foregroundStyle(Palette.faint).fixedSize(horizontal: false, vertical: true)
            } else {
                Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 7) {
                    GridRow {
                        Text("судья").gridColumnAlignment(.leading)
                        Text("твоих"); Text("совпал ±1"); Text("ср. разница"); Text("склонность")
                    }.font(.system(size: 10.5, weight: .medium)).foregroundStyle(Palette.faint)
                    ForEach(rows) { r in
                        GridRow {
                            Text(r.judge).font(.system(size: 12, weight: .medium))
                            Text("\(r.n)")
                            Text("\(Int((r.within1 * 100).rounded()))%").foregroundStyle(r.within1 >= 0.8 ? Palette.done : (r.within1 >= 0.6 ? Palette.waiting : Palette.danger))
                            Text(f1(r.mae))
                            Text(abs(r.bias) < 0.3 ? "ровно" : (r.bias > 0 ? "щедрее на \(f1(r.bias))" : "строже на \(f1(-r.bias))")).foregroundStyle(Palette.muted)
                        }.font(.system(size: 12)).monospacedDigit()
                    }
                }.fixedSize()
                if rows.contains(where: { $0.n < 10 }) {
                    Text("Меньше 10 твоих оценок — вывод пока ненадёжный.").font(.system(size: 11)).foregroundStyle(Palette.faint)
                }
            }
        }
    }

    // MARK: - Последние оценки

    private func recent(_ steps: [RatedStep]) -> some View {
        let last = steps.sorted { $0.score.ts > $1.score.ts }.prefix(30)
        let df: DateFormatter = { let d = DateFormatter(); d.dateFormat = "dd.MM HH:mm"; return d }()
        return card("Последние оценки", hint: last.isEmpty ? "" : "клик — открыть задачу") {
            if last.isEmpty {
                Text("Пока пусто.").font(.system(size: 12)).foregroundStyle(Palette.faint)
            }
            VStack(spacing: 0) {
                ForEach(Array(last.enumerated()), id: \.offset) { i, r in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(f1(r.value)).font(.system(size: 13, weight: .bold)).foregroundStyle(scoreColor(r.value)).monospacedDigit()
                            .frame(width: 30, alignment: .leading)
                        Text(df.string(from: r.score.ts)).font(.system(size: 11)).foregroundStyle(Palette.faint).monospacedDigit().frame(width: 74, alignment: .leading)
                        if let e = Engine(rawValue: r.score.engine) { EngineBadge(engine: e, label: e.title).frame(width: 96, alignment: .leading) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("#\(r.task.id) \(r.task.title)").font(.system(size: 12, weight: .medium)).lineLimit(1)
                            Text("\(r.score.label) · \(r.score.kind)\(r.score.mine != nil ? " · твоя оценка" : "")").font(.system(size: 10.5)).foregroundStyle(Palette.faint).lineLimit(1)
                        }.frame(width: 300, alignment: .leading)
                        Text(r.score.why).font(.system(size: 11.5)).foregroundStyle(Palette.muted).lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 7).padding(.horizontal, 8)
                    .background(i % 2 == 1 ? Color.white.opacity(0.03) : Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture { openTask = r.task.id }
                }
            }
        }
    }
}
