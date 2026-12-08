import SwiftUI
import AppKit

struct PriorityIcon: View {
    let priority: Int
    var body: some View {
        switch priority {
        case 1: Image(systemName: "exclamationmark.square.fill").foregroundStyle(Color(hex: 0xF2994A)).font(.system(size: 12))
        case 2, 3, 4:
            HStack(alignment: .bottom, spacing: 1) {
                ForEach(0..<3) { i in
                    RoundedRectangle(cornerRadius: 1).fill(i < 4 - priority ? Palette.muted : Color(hex: 0x3A3F46))
                        .frame(width: 3, height: CGFloat(4 + i * 3))
                }
            }.frame(width: 12, height: 12)
        default: Text("···").font(.system(size: 10)).foregroundStyle(Palette.faint).frame(width: 12)
        }
    }
}

/// Простой перенос строк для меток.
struct FlowRow: Layout {
    var spacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 260
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > w, x > 0 { x = 0; y += line + spacing; line = 0 }
            x += sz.width + spacing; line = max(line, sz.height)
        }
        return CGSize(width: w, height: y + line)
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = b.minX, y = b.minY, line: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > b.maxX, x > b.minX { x = b.minX; y += line + spacing; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += sz.width + spacing; line = max(line, sz.height)
        }
    }
}

/// Ввод личного API-ключа Linear.
struct LinearKeyForm: View {
    @EnvironmentObject var linear: LinearSync
    @State private var key = ""
    var onDone: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Подключить Linear").font(.system(size: 17, weight: .semibold))
            Text("Пульт только читает Linear: твои задачи и их статусы. В Linear он ничего не пишет.")
                .font(.system(size: 13)).foregroundStyle(Palette.muted)
            Text("1. Linear → Settings → Security & access → Personal API keys → New key (хватит доступа Read).\n2. Вставь ключ сюда — он сохранится в Связке ключей macOS.")
                .font(.system(size: 12)).foregroundStyle(Palette.muted)
            SecureField("lin_api_…", text: $key).textFieldStyle(.roundedBorder)
            if linear.hasKey {
                Text("Сейчас ключ берётся из: \(linear.keySource). Свой ключ здесь — только если нужен другой.")
                    .font(.system(size: 12)).foregroundStyle(Palette.done)
            }
            if let e = linear.error { Text(e).font(.system(size: 12)).foregroundStyle(Palette.danger) }
            HStack {
                if linear.keySource == "Связка ключей" {
                    Button("Удалить ключ", role: .destructive) { linear.clearKey() }
                }
                Spacer()
                if linear.syncing { ProgressView().controlSize(.small) }
                Button("Сохранить и синхронизировать") {
                    Task { await linear.setKey(key); key = ""; if linear.error == nil { onDone?() } }
                }.keyboardShortcut(.defaultAction).disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || linear.syncing)
            }
        }
    }
}

struct LinearKeySheet: View {
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .trailing) {
            LinearKeyForm(onDone: { dismiss() })
            Button("Закрыть") { dismiss() }
        }.padding(22).frame(width: 520)
    }
}

/// Какая команда Linear — какой проект Пульта. Доска связанного проекта становится зеркалом команды.
struct LinearLinksSheet: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var linear: LinearSync
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Команды Linear → проекты Пульта").font(.system(size: 17, weight: .semibold))
            Text("Доска связанного проекта показывает колонки и задачи этой команды; «Запустить агентов» по умолчанию ставит задачу в этот проект.")
                .font(.system(size: 12)).foregroundStyle(Palette.muted)
            ForEach(linear.teams.sorted { linear.issues(teamKeys: [$0.key]).count > linear.issues(teamKeys: [$1.key]).count }) { t in
                HStack {
                    Text(t.key).font(.system(size: 12, design: .monospaced)).frame(width: 60, alignment: .leading)
                    Text(t.name).frame(width: 180, alignment: .leading)
                    Text("\(linear.issues(teamKeys: [t.key]).count) задач").font(.system(size: 12)).foregroundStyle(Palette.faint).frame(width: 70)
                    Picker("", selection: Binding(
                        get: { store.project(forTeam: t.key)?.id },
                        set: { store.linkLinearTeam(t.key, to: $0) })) {
                        Text("— не связана —").tag(UUID?.none)
                        ForEach(store.projects) { p in Text(p.name).tag(Optional(p.id)) }
                    }.labelsHidden()
                }
            }
            HStack { Spacer(); Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(22).frame(width: 600)
    }
}
