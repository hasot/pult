import SwiftUI
import AppKit

/// Настройщик: нейросеть сама смотрит, что есть на Маке (`pult scan`), предлагает проекты и настройки,
/// спрашивает и применяет согласованное командами `pult project …` / `pult config …`.
@MainActor
final class SetupChat: ObservableObject {
    struct Msg: Identifiable { let id = UUID(); let mine: Bool; let text: String }
    @Published var msgs: [Msg] = []
    @Published var streaming = ""
    @Published var activity: String?
    @Published var error: String?
    @Published private(set) var engine: Engine?
    private var session: AgentSession?

    var busy: Bool { activity != nil }

    static func brief(_ bin: String) -> String {
        """
        Ты — настройщик Пульта. Пульт — macOS-приложение, которое управляет агентами Claude Code, Codex и Gemini: \
        задачи и чаты в отдельных git worktree, флоу из этапов, обсуждения нескольких моделей, слепая оценка их работы. \
        Пользователь только что открыл Пульт — настрой его под этот Мак вместе с ним. Говори по-русски, коротко и по делу.

        Твой инструмент — CLI Пульта `\(bin)/pult`:
        - `pult scan` — JSON: git-проекты (где лежат, последний коммит, сколько сессий Claude Code и Codex и когда), волты Обсидиана, программы, есть ли LINEAR_API_KEY, текущие настройки.
        - `pult project list` · `pult project add <папка> [--group <папка в сайдбаре>] [--linear <ключи команд Linear через запятую>]` · `pult project set <имя> …` · `pult project remove <имя>`.
        - `pult config show` · `pult config set <ключ> <значение>`. Ключи: vault — волт Обсидиана, туда пишутся заметки задач и рейтинг моделей; \
        vaultFolder — папка Пульта внутри волта (по умолчанию «Пульт»); worktreeSetup — общий скрипт подготовки worktree (env-файлы, пакеты), \
        если в репозитории нет своего .pult/setup.sh; envDonors — папка с другими чекаутами репозиториев, откуда копировать недостающие .env; \
        requestsDir — папка внешнего слушателя запросов (jobs/*.json); adapters — папка с адаптерами ACP.

        Как работаешь:
        1. Запусти `pult scan` и осмотрись сам, только чтение: какие проекты живые (свежие коммиты, сессии Claude/Codex), \
        что похоже на работу, что на личное, есть ли в репозиториях .pult/setup.sh или похожие скрипты подготовки.
        2. Предложи пользователю коротким нумерованным списком: какие проекты добавить (и в какие папки — например «Работа», «Личное»), \
        какой волт Обсидиана подключить или работать без него, другие настройки — только если нашёл для них основания. \
        По каждому пункту одна строка: что и почему. Спроси, что добавить, а что нет.
        3. Ничего не меняй, пока пользователь не ответил. Потом примени только согласованное командами pult и проверь `pult project list` и `pult config show`.
        4. В конце в двух-трёх строках: что настроено и что поменять потом можно на экране «Настройки Пульта» или попросив любого агента в Пульте.

        Нельзя: менять файлы проектов, ставить программы, трогать git, читать содержимое .env и ключей.
        """
    }

    func start(_ e: Engine) {
        guard session == nil else { return }
        engine = e
        error = nil
        activity = "Запускаю \(e.title)"
        let bin = Paths.pultBin
        var env = UserEnv.merged
        env["PATH"] = bin + ":" + (env["PATH"] ?? "")
        env["PULT_SUPPORT"] = Paths.support.path
        let s = AgentSession(engine: e, model: "", roleId: "setup", cwd: Paths.home, env: env)
        s.onChunk = { [weak self] c in Task { @MainActor in
            self?.streaming += c
            if self?.activity != nil { self?.activity = "Пишет" }
        } }
        s.onTool = { [weak self] t in Task { @MainActor in self?.activity = t } }
        session = s
        Task {
            do {
                try await s.open(cwd: Paths.home)
                await turn(Self.brief(bin) + "\n\nНачни: осмотрись и предложи настройку.")
            } catch {
                self.error = "\(e.title) не запустился: \(error.localizedDescription)"
                self.activity = nil
                self.session = nil
            }
        }
    }

    func send(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let _ = session, !busy else { return }
        msgs.append(Msg(mine: true, text: t))
        Task { await turn(t) }
    }

    private func turn(_ text: String) async {
        guard let s = session else { return }
        activity = "Думает"
        streaming = ""
        do {
            let r = try await s.prompt(text)
            let reply = AppStore.cleanAgentText(r.isEmpty ? streaming : r)
            if !reply.isEmpty { msgs.append(Msg(mine: false, text: reply)) }
        } catch {
            self.error = error.localizedDescription
        }
        streaming = ""
        activity = nil
    }

    func stop() { session?.cancel() }

    func close() {
        session?.close()
        session = nil
        engine = nil
        activity = nil
    }
}

/// Мастер первого запуска: что есть на Маке → настройщик-нейросеть находит проекты и спрашивает, что добавить.
struct SetupView: View {
    @EnvironmentObject var store: AppStore
    var finish: () -> Void
    @StateObject private var chat = SetupChat()
    @State private var tools: [Detect.Tool] = []
    @State private var installing = false
    @State private var installError: String?
    @State private var step = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Настройка Пульта").font(.system(size: 22, weight: .bold))
                    Text(step == 1 ? "Шаг 1 из 2 · какие модели и программы есть на этом Маке"
                                   : "Шаг 2 из 2 · нейросеть находит проекты и спрашивает, что добавить")
                        .font(.system(size: 13)).foregroundStyle(Palette.muted)
                }
                Spacer()
                Button("Пропустить — настрою сам") { complete() }.buttonStyle(.link)
            }.padding(24)
            Divider().overlay(Palette.border)
            if step == 1 { checks } else { SetupChatView(chat: chat, done: { complete() }) }
        }
        .background(Palette.bg)
        .onAppear { rescan() }
        .onDisappear { chat.close() }
    }

    private var engines: [Engine] { Detect.engines(tools) }

    private var checks: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(tools) { t in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: t.path != nil ? "checkmark.circle.fill" : (t.required ? "xmark.circle.fill" : "circle"))
                            .foregroundStyle(t.path != nil ? Palette.done : (t.required ? Palette.danger : Palette.faint))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.title).font(.system(size: 13, weight: .medium))
                            Text(t.path ?? t.hint).font(.system(size: 11.5, design: t.path != nil ? .monospaced : .default))
                                .foregroundStyle(Palette.muted).textSelection(.enabled)
                        }
                    }
                }
                Divider().overlay(Palette.border).padding(.vertical, 4)
                HStack(alignment: .top, spacing: 10) {
                    let ok = Detect.adaptersInstalled(.claude) && Detect.adaptersInstalled(.codex)
                    Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? Palette.done : Palette.faint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Адаптеры ACP для Claude Code и Codex").font(.system(size: 13, weight: .medium))
                        Text(ok ? Paths.adaptersBin.replacingOccurrences(of: Paths.home, with: "~")
                                : "Через них Пульт говорит с Claude Code и Codex. Поставлю в папку Пульта через npm.")
                            .font(.system(size: 11.5)).foregroundStyle(Palette.muted).textSelection(.enabled)
                        if !ok {
                            HStack {
                                Button(installing ? "Ставлю…" : "Установить адаптеры") { install() }
                                    .disabled(installing || Detect.which("npm") == nil)
                                if installing { ProgressView().controlSize(.small) }
                            }
                        }
                        if let e = installError { Text(e).font(.system(size: 11)).foregroundStyle(Palette.danger).textSelection(.enabled) }
                    }
                }
                Divider().overlay(Palette.border).padding(.vertical, 4)
                Text(engines.isEmpty
                     ? "Пока нет ни одной модели, с которой Пульт может работать: нужен Claude Code или Codex (с адаптерами) либо Gemini (agy). Поставь, войди в аккаунт и нажми «Проверить ещё раз»."
                     : "Готово к работе: \(engines.map(\.title).joined(separator: ", ")). Дальше нейросеть осмотрит Мак, найдёт проекты и спросит, что добавить в Пульт.")
                    .font(.system(size: 13)).foregroundStyle(engines.isEmpty ? Palette.waiting : Palette.text)
                HStack {
                    Button("Проверить ещё раз") { rescan() }
                    Spacer()
                    if !engines.isEmpty {
                        Menu("Настроить с \(engines[0].title)") {
                            ForEach(engines, id: \.self) { e in Button(e.title) { go(e) } }
                        } primaryAction: { go(engines[0]) }
                            .fixedSize()
                    }
                }.padding(.top, 6)
            }.padding(24).frame(maxWidth: 720, alignment: .leading)
        }
    }

    private func rescan() { tools = Detect.scanTools() }

    private func install() {
        installing = true; installError = nil
        Task {
            installError = await Detect.installAdapters()
            installing = false
            rescan()
        }
    }

    private func go(_ e: Engine) { step = 2; chat.start(e) }

    private func complete() {
        chat.close()
        store.saveSettings { $0.onboarded = true }
        finish()
    }
}

/// Переписка с настройщиком.
struct SetupChatView: View {
    @ObservedObject var chat: SetupChat
    var done: () -> Void
    @State private var input = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(chat.msgs) { m in
                            HStack {
                                if m.mine { Spacer(minLength: 80) }
                                Group {
                                    if m.mine { Text(m.text).font(.system(size: 14)).textSelection(.enabled) }
                                    else { MarkdownText(text: m.text) }
                                }
                                .padding(12)
                                .background(m.mine ? Palette.card : Palette.panel, in: RoundedRectangle(cornerRadius: 10))
                                if !m.mine { Spacer(minLength: 40) }
                            }
                        }
                        if !chat.streaming.isEmpty {
                            MarkdownText(text: chat.streaming.replacingOccurrences(of: "\u{1}", with: "")).padding(12)
                                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 10))
                        }
                        if let a = chat.activity {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(a).font(.system(size: 12)).foregroundStyle(Palette.muted).lineLimit(1)
                            }
                        }
                        if let e = chat.error { Text(e).font(.system(size: 12)).foregroundStyle(Palette.danger).textSelection(.enabled) }
                        Color.clear.frame(height: 1).id("end")
                    }.padding(24).frame(maxWidth: 860, alignment: .leading).frame(maxWidth: .infinity)
                }
                .onChange(of: chat.msgs.count) { withAnimation { proxy.scrollTo("end") } }
                .onChange(of: chat.streaming.count / 200) { proxy.scrollTo("end") }
            }
            Divider().overlay(Palette.border)
            HStack(alignment: .bottom, spacing: 10) {
                TextField("Ответ настройщику: «добавь 1 и 3, волт не нужен»…", text: $input, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 14)).lineLimit(1...6)
                    .padding(10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 8))
                    .onSubmit(send)
                if chat.busy { Button("Стоп") { chat.stop() } }
                else { Button("Отправить", action: send).keyboardShortcut(.return, modifiers: []).disabled(input.trimmingCharacters(in: .whitespaces).isEmpty) }
                Button("Готово") { done() }.buttonStyle(.borderedProminent).disabled(chat.busy)
            }.padding(16)
        }
    }

    private func send() {
        guard !chat.busy else { return }
        chat.send(input)
        input = ""
    }
}

/// «Настройки Пульта»: пути и интеграции. То же меняет агент командой `pult config set …`.
struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    @State private var showSetup = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Настройки Пульта").font(.system(size: 22, weight: .bold))
                        Text("Файл \(Settings.url.path.replacingOccurrences(of: Paths.home, with: "~")). Менять можно здесь, попросить любого агента в Пульте (`pult config set …`) или пройти настройку с нейросетью заново.")
                            .font(.system(size: 12)).foregroundStyle(Palette.muted).textSelection(.enabled)
                    }
                    Spacer()
                    Button("Настроить с нейросетью") { showSetup = true }
                }
                row("Волт Обсидиана", "Сюда пишутся заметки задач и рейтинг моделей. Пусто — дело задачи живёт только в Пульте.", \.vault, folder: true,
                    suggest: Detect.obsidianVault())
                row("Папка Пульта в волте", "Относительно корня волта, по умолчанию «Пульт».", \.vaultFolder, folder: false)
                row("Скрипт подготовки worktree", "Общий для всех проектов: ставит env-файлы и пакеты в новый worktree. Свой скрипт проекта — .pult/setup.sh в репозитории, он главнее.", \.worktreeSetup, folder: false, file: true)
                row("Откуда брать .env", "Папка с другими чекаутами репозиториев (<папка>/<репозиторий>/…): недостающие .env копируются из самого свежего.", \.envDonors, folder: true)
                row("Слушатель запросов", "Папка внешнего бота (jobs/*.json, state.json), который ловит просьбы о ревью и анализе — например, упоминания в Slack. Пусто — экран «Запросы ко мне» скрыт.", \.requestsDir, folder: true)
                row("Адаптеры ACP", "Папка node_modules/.bin с claude-agent-acp и codex-acp. Пусто — ищу сам: \(Paths.adaptersBin.replacingOccurrences(of: Paths.home, with: "~"))", \.adapters, folder: true)
            }.padding(28).frame(maxWidth: 860, alignment: .leading)
        }
        .sheet(isPresented: $showSetup) {
            SetupView(finish: { showSetup = false }).environmentObject(store).frame(width: 900, height: 680)
        }
    }

    private func row(_ title: String, _ help: String, _ key: WritableKeyPath<PultSettings, String?>, folder: Bool, file: Bool = false, suggest: String? = nil) -> some View {
        let value = store.settings[keyPath: key]
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(help).font(.system(size: 12)).foregroundStyle(Palette.muted)
            HStack(spacing: 8) {
                Text(value?.replacingOccurrences(of: Paths.home, with: "~") ?? "не задано")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(value == nil ? Palette.faint : Palette.text)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                if let s = suggest, value == nil { Button("Взять \((s as NSString).lastPathComponent)") { store.saveSettings { $0[keyPath: key] = s } }.controlSize(.small) }
                if folder || file {
                    Button("Выбрать…") {
                        let p = NSOpenPanel()
                        p.canChooseDirectories = folder; p.canChooseFiles = file; p.allowsMultipleSelection = false
                        if p.runModal() == .OK, let u = p.url { store.saveSettings { $0[keyPath: key] = u.path } }
                    }.controlSize(.small)
                } else {
                    Button("Изменить…") {
                        let a = NSAlert(); a.messageText = title
                        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24)); f.stringValue = value ?? ""
                        a.accessoryView = f; a.addButton(withTitle: "Сохранить"); a.addButton(withTitle: "Отмена")
                        if a.runModal() == .alertFirstButtonReturn {
                            let v = f.stringValue.trimmingCharacters(in: .whitespaces)
                            store.saveSettings { $0[keyPath: key] = v.isEmpty ? nil : v }
                        }
                    }.controlSize(.small)
                }
                if value != nil { Button("Убрать") { store.saveSettings { $0[keyPath: key] = nil } }.controlSize(.small) }
            }
            .padding(10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
