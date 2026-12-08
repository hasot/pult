import SwiftUI
import Charts

/// Экран «Ретро»: слева история ретро (общие и по проектам), справа выбранное — показатели с изменением
/// к прошлому ретро, графики по `retro/<дата>.json`, разбор модели карточками по темам, полные цифры — свёрнуто.
struct RetroView: View {
    @EnvironmentObject var store: AppStore
    @State private var selected: String?
    @State private var pickPeriod = false
    @State private var from = Date()
    @State private var to = Date()
    @State private var custom = false
    @State private var scope: UUID?

    var body: some View {
        let _ = store.retroVersion
        let docs = store.retroDocs()
        let cur = docs.first { $0.id == selected } ?? docs.first
        let scopeName = scope.flatMap(store.project)?.name
        let start = custom ? from : store.defaultRetroStart(project: scopeName)
        let end = custom ? min(Calendar.current.startOfDay(for: to).addingTimeInterval(86400), Date()) : Date()
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Ретро").font(.system(size: 17, weight: .semibold))
                Text("цель, проекты, общение, процессы").font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer()
                if store.retroRunning {
                    ProgressView().controlSize(.small)
                    Text("Собираю: цифры готовы, модель пишет разбор…").font(.system(size: 11)).foregroundStyle(Palette.muted)
                } else {
                    Picker("", selection: $scope) {
                        Text("Общее").tag(UUID?.none)
                        Divider()
                        ForEach(store.projects) { p in Text(p.name).tag(UUID?.some(p.id)) }
                    }
                    .labelsHidden().frame(width: 170)
                    .help("Общее ретро — вся работа, цель и раздел по каждому проекту. Проект — ретро только по нему.")
                    Button {
                        if !custom { from = store.defaultRetroStart(project: scopeName); to = Date() }
                        pickPeriod.toggle()
                    } label: {
                        Label("\(AppStore.periodText(start, end))\(custom ? "" : (store.previousRetro(before: Date(), project: scopeName) != nil ? " · с прошлого ретро" : " · 7 дней"))", systemImage: "calendar")
                    }
                    .popover(isPresented: $pickPeriod, arrowEdge: .bottom) { periodPicker }
                    Button("Собрать ретро") { Task { await store.runRetro(from: start, to: end, project: scope) } }
                        .keyboardShortcut(.defaultAction)
                }
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            if docs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Ретро ещё не собиралось.").font(.system(size: 14, weight: .medium))
                    Text("Оно собирается само по расписанию (по умолчанию — по пятницам в 18:00, экран «Расписание») или кнопкой справа сверху. Общее ретро сверяет сделанное с целями из Обсидиана (папка goals), разбирает каждый проект, твоё общение с агентами, теги в Slack и кривые процессы; можно собрать и ретро одного проекта. Период — от прошлого ретро до сегодня, даты можно выбрать.")
                        .font(.system(size: 12)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                HStack(spacing: 0) {
                    List(docs, selection: Binding(get: { cur?.id }, set: { selected = $0 })) { d in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.from.flatMap { f in d.to.map { AppStore.periodText(f, $0) } } ?? d.file).font(.system(size: 12.5, weight: .medium))
                            Text(d.project ?? "общее").font(.system(size: 10.5)).foregroundStyle(d.project == nil ? Palette.running : Palette.faint)
                        }.tag(d.id)
                    }
                    .listStyle(.sidebar).frame(width: 190)
                    Divider().overlay(Palette.border)
                    ScrollView {
                        if let cur, let text = try? String(contentsOfFile: cur.path, encoding: .utf8) {
                            RetroDocView(doc: cur, text: text, data: store.loadRetroData(cur))
                                .padding(24).frame(maxWidth: 1180, alignment: .leading)
                        }
                    }.frame(maxWidth: .infinity)
                }
            }
        }.background(Palette.bg)
    }

    private var periodPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Период ретро").font(.system(size: 13, weight: .semibold))
            HStack(spacing: 6) {
                Button("С прошлого ретро") { custom = false; pickPeriod = false }
                Button("7 дней") { set(7) }
                Button("14 дней") { set(14) }
                Button("30 дней") { set(30) }
            }.controlSize(.small)
            DatePicker("С", selection: Binding(get: { from }, set: { from = $0; custom = true }), in: ...Date(), displayedComponents: .date)
            DatePicker("По", selection: Binding(get: { to }, set: { to = $0; custom = true }), in: from...Date(), displayedComponents: .date)
            Text("«По» — включая этот день. Прошлое ретро для сравнения — последнее того же охвата (общее или этого проекта), закончившееся до конца периода.")
                .font(.system(size: 11)).foregroundStyle(Palette.faint).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(width: 340)
    }

    private func set(_ days: Int) {
        to = Date()
        from = Calendar.current.startOfDay(for: Date().addingTimeInterval(-Double(days - 1) * 86400))
        custom = true
    }

    /// Без YAML-шапки заметки.
    static func body(_ md: String) -> String {
        guard md.hasPrefix("---"), let r = md.range(of: "\n---", range: md.index(md.startIndex, offsetBy: 3)..<md.endIndex) else { return md }
        return String(md[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Одно ретро: показатели, графики, разделы карточками.
struct RetroDocView: View {
    let doc: RetroDoc
    let text: String
    let data: RetroData?
    @State private var showNumbers = false

    struct Section: Identifiable { let id: Int; let title: String; let body: String }

    /// Разделы заметки по `## `: разбор модели отдельно от графиков (mermaid — для Обсидиана) и таблиц цифр.
    var sections: (analysis: [Section], numbers: String) {
        var out: [Section] = []
        var numbers = ""
        var title = ""
        var lines: [String] = []
        func flush() {
            let b = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            defer { lines = [] }
            guard !title.isEmpty else { return }
            if title.hasPrefix("Графики") { return }
            if title.hasPrefix("Цифры") { numbers += "## \(title)\n\n\(b)\n\n"; return }
            if !b.isEmpty { out.append(Section(id: out.count, title: title, body: b)) }
        }
        for l in RetroView.body(text).components(separatedBy: "\n") {
            if l.hasPrefix("# ") { continue }
            if l.hasPrefix("## ") { flush(); title = String(l.dropFirst(3)).trimmingCharacters(in: .whitespaces); continue }
            lines.append(l)
        }
        flush()
        return (out, numbers)
    }

    var body: some View {
        let s = sections
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Ретро · \(doc.title)").font(.system(size: 22, weight: .bold))
                Text(doc.project == nil ? "Общее ретро: вся работа, цель и проекты" : "Ретро проекта «\(doc.project!)»")
                    .font(.system(size: 12)).foregroundStyle(Palette.muted)
            }
            if let data, !data.metrics.isEmpty { metricCards(data) }
            if let first = s.analysis.first(where: { $0.title.hasPrefix("Коротко") }) {
                sectionCard(first, accent: Palette.running)
            }
            if let data { RetroCharts(data: data) }
            ForEach(s.analysis.filter { !$0.title.hasPrefix("Коротко") }) { sec in
                if sec.title.hasPrefix("По проектам") { projectCards(sec) } else { sectionCard(sec) }
            }
            if !s.numbers.isEmpty {
                DisclosureGroup(isExpanded: $showNumbers) {
                    MarkdownText(text: s.numbers).padding(.top, 8)
                } label: {
                    Text("Все цифры периода — таблицы").font(.system(size: 13, weight: .semibold))
                }
                .padding(14).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: показатели

    private func metricCards(_ d: RetroData) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], alignment: .leading, spacing: 10) {
            ForEach(d.metrics, id: \.name) { m in
                VStack(alignment: .leading, spacing: 6) {
                    Text(m.name).font(.system(size: 11)).foregroundStyle(Palette.muted).lineLimit(2)
                    Text(fmt(m.cur, m) + m.unit).font(.system(size: 22, weight: .bold, design: .rounded)).monospacedDigit()
                    if let p = m.prev {
                        let delta = m.cur - p
                        let same = abs(delta) < max(0.05, abs(p) * 0.05)
                        let good = (delta > 0) == m.better
                        HStack(spacing: 3) {
                            Image(systemName: same ? "equal" : (delta > 0 ? "arrow.up.right" : "arrow.down.right"))
                            Text(same ? "как в прошлый раз" : "\(delta > 0 ? "+" : "")\(fmt(delta, m))\(m.unit) к прошлому")
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(same ? Palette.faint : (good ? Palette.done : Palette.danger))
                    } else {
                        Text("прошлого нет").font(.system(size: 10.5)).foregroundStyle(Palette.faint)
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func fmt(_ v: Double, _ m: RetroData.Metric) -> String {
        if m.unit == "%" { return "\(Int(v.rounded()))" }
        return v == v.rounded() ? "\(Int(v))" : String(format: "%.1f", v)
    }

    // MARK: разделы

    static func icon(_ title: String) -> (String, Color) {
        let t = title.lowercased()
        if t.hasPrefix("коротко") { return ("text.alignleft", Palette.running) }
        if t.hasPrefix("что изменилось") { return ("arrow.triangle.2.circlepath", Palette.running) }
        if t.hasPrefix("цель") { return ("target", Palette.done) }
        if t.hasPrefix("темы") { return ("square.grid.2x2", Color(hex: 0xC58BF2)) }
        if t.contains("общение") { return ("bubble.left.and.bubble.right", Color(hex: 0x6BD6D6)) }
        if t.contains("slack") { return ("number", Color(hex: 0xF2D46B)) }
        if t.hasPrefix("модели") { return ("cpu", Palette.claude) }
        if t.contains("кривые") || t.contains("плохо") { return ("exclamationmark.triangle", Palette.waiting) }
        if t.contains("хорошо") { return ("hand.thumbsup", Palette.done) }
        if t.contains("поменять") { return ("checklist", Palette.done) }
        return ("doc.text", Palette.muted)
    }

    private func sectionCard(_ s: Section, accent: Color? = nil) -> some View {
        let (icon, color) = Self.icon(s.title)
        return VStack(alignment: .leading, spacing: 10) {
            Label(s.title, systemImage: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(color)
            MarkdownText(text: s.body)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(accent ?? color.opacity(0.7)).frame(width: 3).padding(.vertical, 12)
        }
    }

    /// «По проектам»: карточка на проект — цифры из json и пункты модели.
    private func projectCards(_ s: Section) -> some View {
        var parts: [(String, String)] = []
        var name = "", buf: [String] = []
        for l in s.body.components(separatedBy: "\n") {
            if l.hasPrefix("### ") {
                if !name.isEmpty { parts.append((name, buf.joined(separator: "\n"))) }
                name = String(l.dropFirst(4)).trimmingCharacters(in: .whitespaces); buf = []
            } else { buf.append(l) }
        }
        if !name.isEmpty { parts.append((name, buf.joined(separator: "\n"))) }
        return VStack(alignment: .leading, spacing: 10) {
            Label(s.title, systemImage: "folder").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.text)
            if parts.isEmpty { MarkdownText(text: s.body) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                ForEach(Array(parts.enumerated()), id: \.offset) { i, p in
                    let st = data?.projectStats.first { p.0.localizedCaseInsensitiveContains($0.name) || $0.name.localizedCaseInsensitiveContains(p.0) }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Circle().fill(Palette.projects[i % Palette.projects.count]).frame(width: 8, height: 8)
                            Text(p.0).font(.system(size: 13.5, weight: .semibold))
                            Spacer()
                            if let st { Text(st.group).font(.system(size: 10.5)).foregroundStyle(Palette.faint) }
                        }
                        if let st {
                            HStack(spacing: 12) {
                                stat("\(st.tasks)", "задач"); stat("\(st.mine)", "твоих"); stat("\(st.answers)", "ответов")
                                stat("\(st.done)", "готово"); if st.merged > 0 { stat("\(st.merged)", "PR") }
                                if st.cost > 0 { stat(String(format: "$%.0f", st.cost), "API") }
                            }
                        }
                        MarkdownText(text: p.1.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    .padding(14).frame(maxWidth: .infinity, alignment: .topLeading)
                    .background(Palette.card, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private func stat(_ v: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(v).font(.system(size: 14, weight: .bold, design: .rounded)).monospacedDigit()
            Text(label).font(.system(size: 9.5)).foregroundStyle(Palette.faint)
        }
    }
}

/// Графики ретро.
struct RetroCharts: View {
    let data: RetroData
    static let dayNames = ["пн", "вт", "ср", "чт", "пт", "сб", "вс"]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 420), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
            if data.days.count > 1 { card("Активность по дням", "твои сообщения и ответы моделей") { daily } }
            if !data.projectStats.isEmpty { card("Где ты работал", "твои сообщения агентам по проектам") { projects } }
            if !data.hours.isEmpty { card("Когда ты пишешь агентам", "день недели × час") { heatmap } }
            if Set(data.projectStats.map(\.group)).count > 1 { card("Работа и свои проекты", "доля твоих сообщений") { groups } }
            if !data.tags.isEmpty { card("Теги в Slack", "\(data.tags.count) за период · по каналам") { tags } }
            if !data.models.isEmpty { card("Модели", "ответов за период, стоимость по ценам API") { models } }
        }
    }

    private func card<C: View>(_ title: String, _ hint: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                SectionTitle(text: title)
                Text(hint).font(.system(size: 11)).foregroundStyle(Palette.faint).lineLimit(1)
                Spacer()
            }
            c().frame(height: 200)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
    }

    private var daily: some View {
        Chart {
            ForEach(data.days, id: \.day) { d in
                BarMark(x: .value("День", d.day, unit: .day), y: .value("Сообщений", d.answers))
                    .foregroundStyle(by: .value("Что", "Ответы моделей"))
                BarMark(x: .value("День", d.day, unit: .day), y: .value("Сообщений", d.mine))
                    .foregroundStyle(by: .value("Что", "Твои сообщения"))
                if d.done + d.merged > 0 {
                    PointMark(x: .value("День", d.day, unit: .day), y: .value("Сообщений", 0))
                        .symbol(.diamond).symbolSize(60).foregroundStyle(Palette.done)
                        .annotation(position: .top, spacing: 2) {
                            Text("✓\(d.done + d.merged)").font(.system(size: 9, weight: .semibold)).foregroundStyle(Palette.done)
                        }
                }
            }
        }
        .chartForegroundStyleScale(["Ответы моделей": Palette.running.opacity(0.55), "Твои сообщения": Palette.waiting])
        .chartXAxis { AxisMarks(values: .stride(by: .day, count: max(1, data.days.count / 8))) { _ in
            AxisGridLine().foregroundStyle(Palette.border); AxisValueLabel(format: .dateTime.day().month(.abbreviated)) } }
        .chartYAxis { AxisMarks { _ in AxisGridLine().foregroundStyle(Palette.border); AxisValueLabel() } }
        .chartLegend(position: .top, alignment: .leading)
    }

    private var projects: some View {
        let rows = Array(data.projectStats.prefix(8))
        return Chart(rows, id: \.name) { p in
            BarMark(x: .value("Сообщений", p.mine), y: .value("Проект", p.name))
                .foregroundStyle(by: .value("Папка", p.group))
                .annotation(position: .trailing, spacing: 4) {
                    Text("\(p.mine) · \(p.tasks) задач").font(.system(size: 10)).foregroundStyle(Palette.muted)
                }
        }
        .chartForegroundStyleScale(domain: groupNames, range: groupNames.indices.map { Palette.projects[$0 % Palette.projects.count] })
        .chartXAxis { AxisMarks { _ in AxisGridLine().foregroundStyle(Palette.border); AxisValueLabel() } }
        .chartLegend(position: .top, alignment: .leading)
    }

    private var groupNames: [String] { Array(Set(data.projectStats.map(\.group))).sorted() }

    private var heatmap: some View {
        // дни — числовая ось (0 = пн сверху), чтобы клетка занимала всю строку
        Chart(data.hours, id: \.self) { h in
            RectangleMark(xStart: .value("Час", h.hour), xEnd: .value("Час", h.hour + 1),
                          yStart: .value("День", Double(h.weekday - 1) + 0.08), yEnd: .value("День", Double(h.weekday) - 0.08))
                .foregroundStyle(by: .value("Сообщений", h.n))
                .cornerRadius(2)
        }
        .chartForegroundStyleScale(range: Gradient(colors: [Palette.waiting.opacity(0.2), Palette.waiting]))
        .chartYScale(domain: [7.0, 0.0])
        .chartXScale(domain: 0...24)
        .chartYAxis { AxisMarks(position: .leading, values: (0..<7).map { Double($0) + 0.5 }) { v in
            AxisValueLabel { Text(Self.dayNames[max(0, min(6, Int(v.as(Double.self) ?? 0)))]) } } }
        .chartXAxis { AxisMarks(values: [0, 6, 9, 12, 15, 18, 21, 24]) { v in
            AxisGridLine().foregroundStyle(Palette.border); AxisValueLabel { Text("\(v.as(Int.self) ?? 0):00") } } }
        .chartLegend(.hidden)
    }

    private var groups: some View {
        let byGroup = Dictionary(grouping: data.projectStats, by: \.group).map { (name: $0.key, n: $0.value.map(\.mine).reduce(0, +)) }.sorted { $0.n > $1.n }
        let total = max(1, byGroup.map(\.n).reduce(0, +))
        return Chart(byGroup, id: \.name) { g in
            SectorMark(angle: .value("Сообщений", g.n), innerRadius: .ratio(0.55), angularInset: 1.5)
                .foregroundStyle(by: .value("Папка", g.name))
                .annotation(position: .overlay) {
                    Text("\(Int((Double(g.n) / Double(total) * 100).rounded()))%").font(.system(size: 11, weight: .bold)).foregroundStyle(.black.opacity(0.75))
                }
        }
        .chartForegroundStyleScale(domain: groupNames, range: groupNames.indices.map { Palette.projects[$0 % Palette.projects.count] })
        .chartLegend(position: .trailing, alignment: .center)
    }

    private var tags: some View {
        let rows = Dictionary(grouping: data.tags, by: { $0.where_.isEmpty ? "—" : $0.where_ }).flatMap { w, l in
            Dictionary(grouping: l, by: \.kind).map { RetroData.Count(name: w + "\u{1}" + $0.key, n: $0.value.count) }
        }
        return Chart(rows, id: \.self) { r in
            let p = r.name.components(separatedBy: "\u{1}")
            BarMark(x: .value("Тегов", r.n), y: .value("Канал", p[0]))
                .foregroundStyle(by: .value("Тип", p.count > 1 ? p[1] : ""))
        }
        .chartXAxis { AxisMarks { _ in AxisGridLine().foregroundStyle(Palette.border); AxisValueLabel() } }
        .chartLegend(position: .top, alignment: .leading)
    }

    private var models: some View {
        Chart(data.models, id: \.engine) { m in
            BarMark(x: .value("Модель", m.name), y: .value("Ответов", m.answers))
                .foregroundStyle(Engine(rawValue: m.engine)?.color ?? Palette.muted)
                .annotation(position: .top, spacing: 3) {
                    VStack(spacing: 0) {
                        Text("\(m.answers)").font(.system(size: 11, weight: .semibold))
                        Text([m.cost.map { String(format: "$%.0f", $0) }, m.score.map { String(format: "★ %.1f", $0) }].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 9.5)).foregroundStyle(Palette.muted)
                    }
                }
        }
        .chartYAxis { AxisMarks { _ in AxisGridLine().foregroundStyle(Palette.border); AxisValueLabel() } }
    }
}
