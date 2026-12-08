import SwiftUI

/// Экран «Расписание»: что Пульт запускает сам и когда, история запусков; ниже — что работает прямо сейчас
/// (задачи Пульта, судья, ретро, мои фоновые службы launchd).
struct SchedulesView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var services: ServicesModel
    @Binding var openTask: Int?
    @Binding var screen: Screen
    @State private var editing: PultSchedule?
    @State private var open: UUID?
    @State private var confirmDelete: PultSchedule?
    private static let rel: RelativeDateTimeFormatter = { let f = RelativeDateTimeFormatter(); f.locale = Locale(identifier: "ru"); return f }()
    private static let df: DateFormatter = { let d = DateFormatter(); d.locale = Locale(identifier: "ru"); d.dateFormat = "EE d MMM, HH:mm"; return d }()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Расписание").font(.system(size: 17, weight: .semibold))
                Text("что Пульт запускает сам").font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer()
                Button { editing = PultSchedule(title: "", kind: "task", days: [1, 2, 3, 4, 5], time: "09:00", projectId: store.projects.first?.id, templateId: "chat") } label: {
                    Label("Новое расписание", systemImage: "plus")
                }
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(store.schedules) { s in card(s) }
                    if store.schedules.isEmpty {
                        Text("Расписаний нет. «Новое расписание» — например, ретро по пятницам или ежедневный чат со сбором статистики.")
                            .font(.system(size: 12)).foregroundStyle(Palette.faint)
                    }
                    Text("Расписание срабатывает, пока Пульт открыт. Пропущенный запуск (Мак спал, Пульт был закрыт) выполнится один раз при следующем старте. Агентам: `pult schedule list|add|run|pause|resume|remove`.")
                        .font(.system(size: 11)).foregroundStyle(Palette.faint).fixedSize(horizontal: false, vertical: true)
                    SectionTitle(text: "Сейчас работает").padding(.top, 14)
                    runningNow
                }.padding(24)
            }
        }
        .background(Palette.bg)
        .onAppear { if services.items.isEmpty { services.refresh() } }
        .sheet(item: $editing) { s in ScheduleEditor(schedule: s) { store.saveScheduleEdit($0) } }
        .alert("Удалить расписание «\(confirmDelete?.title ?? "")»?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("Удалить", role: .destructive) {
                if let s = confirmDelete { store.schedules.removeAll { $0.id == s.id }; store.saveSchedules() }
                confirmDelete = nil
            }
            Button("Отмена", role: .cancel) { confirmDelete = nil }
        }
    }

    private func card(_ s: PultSchedule) -> some View {
        let next = s.paused ? nil : s.next(after: s.lastRun.map { max($0, Date()) } ?? Date())
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: s.kind == "retro" ? "text.badge.checkmark" : "calendar.badge.clock")
                    .font(.system(size: 18)).foregroundStyle(s.paused ? Palette.faint : Palette.running).frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(s.title).font(.system(size: 14, weight: .semibold))
                        Chip(text: s.ruleText)
                        if s.paused { Chip(text: "пауза", fg: Palette.waiting) }
                    }
                    Text(subtitle(s)).font(.system(size: 11.5)).foregroundStyle(Palette.muted).lineLimit(2)
                    HStack(spacing: 10) {
                        if let next { Text("Следующий: \(Self.df.string(from: next)) (\(Self.rel.localizedString(for: next, relativeTo: Date())))") }
                        if let r = s.runs.first {
                            Text("·")
                            Image(systemName: r.ok ? "checkmark.circle" : "exclamationmark.triangle").foregroundStyle(r.ok ? Palette.done : Palette.danger)
                            Text("\(Self.rel.localizedString(for: r.at, relativeTo: Date())): \(r.text)")
                            if let tid = r.taskId { Button("открыть") { openTask = tid }.buttonStyle(.link) }
                            if s.kind == "retro" && r.ok { Button("читать") { screen = .retro }.buttonStyle(.link) }
                        }
                    }.font(.system(size: 11)).foregroundStyle(Palette.faint)
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Button("Запустить сейчас") { store.runSchedule(s.id) }
                        .disabled(s.kind == "retro" && store.retroRunning)
                    Button(s.paused ? "Включить" : "Пауза") {
                        store.updateSchedule(s.id) { $0.paused.toggle(); if !$0.paused { $0.lastRun = Date() } }
                    }
                    Menu {
                        Button("Изменить…") { editing = s }
                        if !s.runs.isEmpty { Button(open == s.id ? "Скрыть историю" : "История запусков") { open = open == s.id ? nil : s.id } }
                        Divider()
                        Button("Удалить…", role: .destructive) { confirmDelete = s }
                    } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }.controlSize(.small)
            }
            if open == s.id {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(s.runs.enumerated()), id: \.offset) { _, r in
                        HStack(spacing: 8) {
                            Image(systemName: r.ok ? "checkmark.circle" : "exclamationmark.triangle").foregroundStyle(r.ok ? Palette.done : Palette.danger)
                            Text(Self.df.string(from: r.at)).foregroundStyle(Palette.faint).frame(width: 130, alignment: .leading)
                            Text(r.text)
                            if let tid = r.taskId { Button("#\(tid)") { openTask = tid }.buttonStyle(.link) }
                        }.font(.system(size: 11.5))
                    }
                }.padding(.leading, 38)
            }
        }
        .padding(12).background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
        .opacity(s.paused ? 0.75 : 1)
    }

    private func subtitle(_ s: PultSchedule) -> String {
        if s.kind == "retro" { return "Цифры недели без модели + разбор моделью: что хорошо, что плохо, что поменять. Экран «Ретро» и Обсидиан." }
        let p = s.projectId.flatMap(store.project)?.name ?? "проект не найден"
        let tpl = store.template(s.templateId ?? "chat")
        let how = (tpl?.stages.isEmpty ?? true) ? "чат · \(Engine(rawValue: s.engine ?? "claude")?.title ?? "Claude Code")" : "флоу «\(tpl?.name ?? "")»"
        return "\(p) · \(how)" + (s.body.isEmpty ? "" : " — " + s.body.replacingOccurrences(of: "\n", with: " ").prefix(160))
    }

    private var runningNow: some View {
        let running = store.tasks.filter { ($0.status == .running || $0.status == .queue || store.chatBusy($0.id)) && !$0.isExternal }
        let mine = services.items.filter(\.mine)
        return VStack(alignment: .leading, spacing: 8) {
            if running.isEmpty && store.judgingNow == nil && !store.retroRunning {
                Text("Агенты Пульта сейчас не работают.").font(.system(size: 12)).foregroundStyle(Palette.faint)
            }
            ForEach(running) { t in
                HStack(spacing: 10) {
                    Circle().fill(Palette.running).frame(width: 7, height: 7)
                    Text("#\(t.id) \(t.title)").font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(store.project(t.projectId)?.name ?? "").font(.system(size: 11)).foregroundStyle(Palette.faint)
                    if t.source == "расписание" { Chip(text: "по расписанию") }
                    Spacer()
                    Button("открыть") { openTask = t.id }.buttonStyle(.link).font(.system(size: 11))
                }
            }
            if let j = store.judgingNow {
                Label("Судья оценивает #\(j)\(store.judgeQueue.isEmpty ? "" : ", в очереди \(store.judgeQueue.count)")", systemImage: "checkmark.seal")
                    .font(.system(size: 12)).foregroundStyle(Palette.muted)
            }
            if store.retroRunning { Label("Собирается ретро недели", systemImage: "text.badge.checkmark").font(.system(size: 12)).foregroundStyle(Palette.muted) }
            if !mine.isEmpty {
                HStack {
                    Text("Мои фоновые службы (launchd)").font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.faint)
                    Button("подробно") { screen = .services }.buttonStyle(.link).font(.system(size: 11))
                }.padding(.top, 6)
                ForEach(mine) { s in
                    HStack(spacing: 10) {
                        Circle().fill(s.running ? Palette.running : (s.loaded ? Palette.done : Palette.faint)).frame(width: 7, height: 7)
                        Text(s.title).font(.system(size: 12.5, weight: .medium))
                        Text(s.schedule).font(.system(size: 11)).foregroundStyle(Palette.muted)
                        Spacer()
                        Text(s.running ? "работает" : (s.loaded ? (s.lastActivity.map { "был " + Self.rel.localizedString(for: $0, relativeTo: Date()) } ?? "включена") : "выключена"))
                            .font(.system(size: 11)).foregroundStyle(Palette.faint)
                    }
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
    }
}

extension AppStore {
    func saveScheduleEdit(_ s: PultSchedule) {
        if let i = schedules.firstIndex(where: { $0.id == s.id }) { schedules[i] = s } else { schedules.append(s) }
        saveSchedules()
    }
}

/// Новое расписание или правка: что запускать и когда.
struct ScheduleEditor: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State var schedule: PultSchedule
    let save: (PultSchedule) -> Void
    @State private var hourly = false
    @State private var at = Date()

    var body: some View {
        let isNew = !store.schedules.contains { $0.id == schedule.id }
        let isChat = store.template(schedule.templateId ?? "chat")?.stages.isEmpty ?? true
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "Новое расписание" : "Расписание").font(.system(size: 16, weight: .semibold))
            Form {
                TextField("Название", text: $schedule.title, prompt: Text("Например: статистика продаж"))
                Picker("Что запускать", selection: $schedule.kind) {
                    Text("Задачу в проекте").tag("task")
                    Text("Ретро недели").tag("retro")
                }
                if schedule.kind == "task" {
                    Picker("Проект", selection: $schedule.projectId) {
                        ForEach(store.projects) { p in Text(p.name).tag(UUID?.some(p.id)) }
                    }
                    Picker("Флоу", selection: Binding(get: { schedule.templateId ?? "chat" }, set: { schedule.templateId = $0 })) {
                        ForEach(store.templates) { t in Text(t.name).tag(t.id) }
                    }
                    if isChat {
                        Picker("Модель", selection: Binding(get: { schedule.engine ?? "claude" }, set: { schedule.engine = $0 })) {
                            ForEach(Engine.allCases) { e in Text(e.title).tag(e.rawValue) }
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Задание").font(.system(size: 12))
                        TextEditor(text: $schedule.body).font(.system(size: 12.5)).frame(height: 110)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Palette.border))
                    }
                }
                Picker("Когда", selection: $hourly) {
                    Text("по дням недели").tag(false)
                    Text("раз в N часов").tag(true)
                }.pickerStyle(.segmented)
                if hourly {
                    Stepper("Раз в \(schedule.everyHours ?? 6) ч", value: Binding(get: { schedule.everyHours ?? 6 }, set: { schedule.everyHours = $0 }), in: 1...168)
                } else {
                    HStack(spacing: 4) {
                        ForEach(1...7, id: \.self) { d in
                            let on = schedule.days.contains(d)
                            Button(PultSchedule.dayNames[d - 1]) {
                                if on { schedule.days.removeAll { $0 == d } } else { schedule.days.append(d); schedule.days.sort() }
                            }
                            .buttonStyle(.plain).frame(width: 34, height: 24)
                            .background(on ? Palette.running.opacity(0.25) : Palette.card, in: RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(on ? Palette.text : Palette.muted)
                        }
                        Text(schedule.days.isEmpty ? "каждый день" : "").font(.system(size: 11)).foregroundStyle(Palette.faint).padding(.leading, 6)
                    }
                    DatePicker("Время", selection: $at, displayedComponents: .hourAndMinute)
                }
            }.formStyle(.grouped)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    var s = schedule
                    if hourly { s.everyHours = s.everyHours ?? 6 } else {
                        s.everyHours = nil
                        let c = Calendar.current.dateComponents([.hour, .minute], from: at)
                        s.time = String(format: "%02d:%02d", c.hour ?? 9, c.minute ?? 0)
                    }
                    if s.title.trimmingCharacters(in: .whitespaces).isEmpty { s.title = s.kind == "retro" ? "Ретро недели" : "Задача по расписанию" }
                    // новое — считать сроки с этой минуты, без догона «пропущенного» прошлого
                    if isNew { s.createdAt = Date() }
                    save(s)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
                    .disabled(schedule.kind == "task" && schedule.projectId == nil)
            }
        }
        .padding(20).frame(width: 520)
        .onAppear {
            hourly = schedule.everyHours != nil
            let hm = schedule.time.split(separator: ":").compactMap { Int($0) }
            if hm.count == 2 { at = Calendar.current.date(bySettingHour: hm[0], minute: hm[1], second: 0, of: Date()) ?? Date() }
        }
    }
}

/// Экран «Ретро недели»: список ретро и сам разбор; собрать сейчас — по умолчанию с конца прошлого ретро до сегодня,
/// или за выбранные даты (если ретро долго не делали).
struct RetroView: View {
    @EnvironmentObject var store: AppStore
    @State private var selected: String?
    @State private var pickPeriod = false
    @State private var from = Date()
    @State private var to = Date()
    @State private var custom = false

    var body: some View {
        let _ = store.retroVersion
        let docs = store.retroDocs()
        let cur = docs.first { $0.id == selected } ?? docs.first
        let start = custom ? from : store.defaultRetroStart()
        let end = custom ? min(Calendar.current.startOfDay(for: to).addingTimeInterval(86400), Date()) : Date()
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Ретро").font(.system(size: 17, weight: .semibold))
                Text("что получилось, что нет и что поменять").font(.system(size: 12)).foregroundStyle(Palette.muted)
                Spacer()
                if store.retroRunning {
                    ProgressView().controlSize(.small)
                    Text("Собираю: цифры готовы, модель пишет разбор…").font(.system(size: 11)).foregroundStyle(Palette.muted)
                } else {
                    Button {
                        if !custom { from = store.defaultRetroStart(); to = Date() }
                        pickPeriod.toggle()
                    } label: {
                        Label("\(AppStore.periodText(start, end))\(custom ? "" : (store.previousRetro(before: Date()) != nil ? " · с прошлого ретро" : " · 7 дней"))", systemImage: "calendar")
                    }
                    .popover(isPresented: $pickPeriod, arrowEdge: .bottom) { periodPicker }
                    Button("Собрать ретро") { Task { await store.runRetro(from: start, to: end) } }
                        .keyboardShortcut(.defaultAction)
                }
            }.padding(.horizontal, 24).frame(height: 56)
            Divider().overlay(Palette.border)
            if docs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Ретро ещё не собиралось.").font(.system(size: 14, weight: .medium))
                    Text("Оно собирается само по расписанию (по умолчанию — по пятницам в 18:00, экран «Расписание») или кнопкой справа сверху. Период — от прошлого ретро до сегодня, даты можно выбрать. Пульт считает цифры сам, сравнивает с прошлым ретро, а модель пишет разбор и проверяет, что стало с прошлыми «что поменять». Итог — здесь и заметкой в Обсидиане, в папке «Ретро».")
                        .font(.system(size: 12)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                HStack(spacing: 0) {
                    List(docs, selection: Binding(get: { cur?.id }, set: { selected = $0 })) { d in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.title).font(.system(size: 12.5, weight: .medium))
                            Text(d.file).font(.system(size: 10.5)).foregroundStyle(Palette.faint)
                        }.tag(d.id)
                    }
                    .listStyle(.sidebar).frame(width: 180)
                    Divider().overlay(Palette.border)
                    ScrollView {
                        if let cur, let text = try? String(contentsOfFile: cur.path, encoding: .utf8) {
                            MarkdownText(text: Self.body(text)).padding(24).frame(maxWidth: 1000, alignment: .leading)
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
            Text("«По» — включая этот день. Прошлое ретро для сравнения — последнее, закончившееся до конца периода.")
                .font(.system(size: 11)).foregroundStyle(Palette.faint).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(width: 320)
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
