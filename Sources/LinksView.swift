import SwiftUI
import WebKit

private let sourceNames = ["final": "Конечная ссылка", "nav": "Переход", "request": "Сетевой запрос",
                           "api": "Ответ сайта", "page": "Элемент страницы", "script": "Скрипт страницы",
                           "click": "Нажатие", "popup": "Всплывающее окно", "window": "Новое окно"]

struct LinksView: View {
    @EnvironmentObject var b: Browser
    @ObservedObject var library = Library.shared
    @AppStorage("confirmed_only") private var confirmedOnly = false
    @State private var manual = ""
    @State private var search = ""

    private var shown: [Grab] {
        library.links.filter { g in
            (!confirmedOnly || g.confirmed == true)
                && (search.isEmpty || g.url.localizedCaseInsensitiveContains(search) || g.title.localizedCaseInsensitiveContains(search))
        }
        .sorted { a, c in
            (a.confirmed == true) != (c.confirmed == true) ? a.confirmed == true : (a.time ?? 0) > (c.time ?? 0)
        }
    }

    /// Подтверждённые и не отправленные, по имени: части архива уйдут по порядку.
    private var unsent: [Grab] {
        library.links.filter { $0.confirmed == true && $0.sent != true }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Вставить ссылку вручную", text: $manual)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { library.add(linksIn(manual)); manual = "" }
                    PasteButton(payloadType: String.self) { texts in
                        Task { @MainActor in library.add(texts.flatMap(linksIn)) }
                    }
                    Toggle("Только подтверждённые", isOn: $confirmedOnly)
                    if unsent.count > 1 {
                        Button("Отправить все на PS4 (\(unsent.count))") { Sender.shared.send(unsent) }
                    }
                }
                if shown.isEmpty {
                    Text("Пока нет ссылок. Нажмите на сайте кнопку скачивания, и прямая ссылка появится здесь.")
                        .foregroundStyle(.secondary)
                }
                ForEach(shown) { row($0) }
            }
            .navigationTitle("Ссылки")
            .searchable(text: $search, prompt: "Поиск по ссылкам")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    NavigationLink { HistoryView() } label: { Image(systemName: "clock.arrow.circlepath") }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button { Sender.shared.showOptions() } label: { Image(systemName: "slider.horizontal.3") }
                    Button { library.links = []; toast("Ссылки очищены") } label: { Image(systemName: "trash") }
                }
            }
        }
    }

    private func row(_ g: Grab) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(g.title, systemImage: g.confirmed == true ? "checkmark.circle.fill" : "doc").lineLimit(2)
            Text(meta(g)).font(.caption).foregroundStyle(g.confirmed == true ? Color.green : Color.secondary)
            Text(g.url).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            HStack {
                Button(g.sent == true ? "Отправлено ✓" : "На PS4") { Sender.shared.send([g]) }.buttonStyle(.borderedProminent)
                Spacer()
                Button { UIPasteboard.general.string = g.url; toast("Ссылка скопирована") } label: { Image(systemName: "doc.on.doc") }
                Button { share([g.url]) } label: { Image(systemName: "square.and.arrow.up") }
            }.buttonStyle(.borderless)
        }
        .swipeActions { Button("Убрать", role: .destructive) { library.links.removeAll { $0.url == g.url } } }
    }

    private func meta(_ g: Grab) -> String {
        var parts = [g.confirmed == true ? "Подтверждена" : "Возможная", sourceNames[g.source ?? "page"] ?? "Страница"]
        if let size = g.size, size > 0 { parts.append(sizeText(size)) }
        return parts.joined(separator: " · ")
    }
}

struct HistoryView: View {
    @EnvironmentObject var b: Browser
    @ObservedObject var library = Library.shared
    @State private var search = ""

    private var found: [HistoryEntry] {
        search.isEmpty ? library.history : library.history.filter { e in
            [e.url, e.name, e.page ?? ""].contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        List {
            if found.isEmpty { Text("Пока нет сохранённых ссылок.").foregroundStyle(.secondary) }
            ForEach(found) { row($0) }
        }
        .navigationTitle("История ссылок")
        .searchable(text: $search, prompt: "Поиск ссылок")
        .toolbar {
            Button("Экспорт") { share([library.history.map(\.url).joined(separator: "\n")]) }.disabled(library.history.isEmpty)
            Button("Очистить") { confirm("Удалить все сохранённые ссылки?", yes: "Очистить") { library.history = [] } }
        }
    }

    private func row(_ e: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(e.name).lineLimit(2)
            Text([cleanHost(e.page ?? e.url), agoText(e.time), e.size.map(sizeText) ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            Text(e.url).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            HStack {
                Button("На PS4") { send(e) }.buttonStyle(.borderedProminent)
                Spacer()
                if let page = e.page { Button("Открыть страницу") { b.openShared(page) } }
                Button { UIPasteboard.general.string = e.url; toast("Ссылка скопирована") } label: { Image(systemName: "doc.on.doc") }
                Button { share([e.url]) } label: { Image(systemName: "square.and.arrow.up") }
            }.buttonStyle(.borderless).font(.callout)
        }
        .swipeActions { Button("Убрать", role: .destructive) { remove(e) } }
    }

    private func remove(_ e: HistoryEntry) {
        guard let i = library.history.firstIndex(of: e) else { return }
        library.history.remove(at: i)
        toast("Удалено", action: "Отменить") { library.history.insert(e, at: min(i, library.history.count)) }
    }

    private func send(_ e: HistoryEntry) {
        Task {
            let host = URL(string: e.url)?.host ?? ""
            let cookie = await WKWebsiteDataStore.default().httpCookieStore.allCookies().filter {
                let dot = $0.domain.hasPrefix(".")
                let d = dot ? String($0.domain.dropFirst()) : $0.domain
                return host == d || (dot && host.hasSuffix("." + d))
            }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            Sender.shared.send([Grab(url: e.url, page: e.page, cookie: cookie, name: e.name, size: e.size)])
        }
    }
}
