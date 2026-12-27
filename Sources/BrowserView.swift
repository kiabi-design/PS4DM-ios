import SwiftUI

struct BrowserView: View {
    @EnvironmentObject var b: Browser
    @ObservedObject var library = Library.shared
    @ObservedObject var passwords = Passwords.shared
    @State private var showFavorites = false

    var body: some View {
        let t = b.tab
        VStack(spacing: 0) {
            topBar(t)
            if !t.home && t.progress < 1 { ProgressView(value: t.progress).progressViewStyle(.linear) }
            if t.home {
                HomeView()
            } else if let web = t.web {
                ZStack {
                    WebView(web: web).id(ObjectIdentifier(web))
                    if let error = t.error { errorPage(error.title, error.message) }
                }
            }
            loginBar(t)
            bottomBar(t)
        }
        .sheet(isPresented: $b.switcher) { TabsView().environmentObject(b) }
        .sheet(isPresented: $showFavorites) {
            NavigationStack {
                ScrollView { FavoritesGrid { showFavorites = false }.padding() }
                    .navigationTitle("Избранное")
                    .toolbar { Button("Добавить") { library.edit(nil, url: b.tab.home ? "" : b.tab.url ?? "") } }
            }
            .environmentObject(b)
        }
    }

    private func topBar(_ t: BTab) -> some View {
        HStack {
            Image(systemName: t.incognito ? "eyeglasses" : !t.home && t.url?.hasPrefix("https") == true ? "lock.fill" : "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Поиск или ссылка", text: $b.address)
                .textFieldStyle(.roundedBorder).keyboardType(.webSearch)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit { b.open(b.address) }
            if t.home {
                PasteButton(payloadType: String.self) { texts in
                    Task { @MainActor in b.open(texts.first ?? "") }
                }.labelStyle(.iconOnly)
            } else {
                Button {
                    if let url = t.url {
                        if let f = library.favorite(for: url) { library.remove(f) } else { library.edit(nil, url: url) }
                    }
                } label: { Image(systemName: library.favorite(for: t.url ?? "") == nil ? "star" : "star.fill") }
            }
            Button { b.openPS4Page() } label: { Image(systemName: "gamecontroller.fill") }
        }
        .padding(8)
    }

    private func errorPage(_ title: String, _ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
            Text(title).font(.headline)
            Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Повторить") { b.retry() }.buttonStyle(.borderedProminent)
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.systemBackground))
    }

    @ViewBuilder private func loginBar(_ t: BTab) -> some View {
        let creds = !t.home && t.loginForm && !t.loginDismissed && passwords.offerFill
            ? passwords.forHost(cleanHost(t.url ?? "")) : []
        if let first = creds.first {
            HStack {
                Image(systemName: "key.fill")
                if creds.count == 1 {
                    Text("Сохранён вход: \(name(first))").lineLimit(1)
                    Spacer()
                    Button("Заполнить") { b.fill(t, first) }
                } else {
                    Text("Входов для сайта: \(creds.count)")
                    Spacer()
                    Menu("Выбрать") { ForEach(creds) { c in Button(name(c)) { b.fill(t, c) } } }
                }
                Button { t.loginDismissed = true; b.objectWillChange.send() } label: { Image(systemName: "xmark") }
            }
            .font(.callout).padding(10).background(Color(.secondarySystemBackground))
        }
    }

    private func name(_ c: Cred) -> String { c.user.isEmpty ? "(без имени)" : c.user }

    private func bottomBar(_ t: BTab) -> some View {
        HStack {
            Group {
                Button { b.back() } label: { Image(systemName: "chevron.left") }
                Spacer()
                Button { t.web?.goForward() } label: { Image(systemName: "chevron.right") }
                Spacer()
                Button { b.goHome() } label: { Image(systemName: "house") }
                Spacer()
            }
            Button { showFavorites = true } label: { Image(systemName: "book") }
            Spacer()
            Button { b.openSwitcher() } label: { Label("\(b.tabs.count)", systemImage: "square.on.square") }
            Spacer()
            Menu {
                Button("Новая вкладка") { b.newTab() }
                Button("Новая вкладка инкогнито") {
                    b.newTab(incognito: true)
                    toast("Инкогнито: cookies и история не сохраняются")
                }
                Button("Закрыть вкладку", role: .destructive) { b.close(b.tab, undo: true) }
                Toggle("Версия для ПК", isOn: $b.desktop)
                if !t.home {
                    Button("Обновить") { t.web?.reload() }
                    if let url = t.url {
                        Button("Поделиться") { share([url]) }
                        if Adblock.shared.enabled {
                            Button(Adblock.shared.isAllowed(url) ? "Блокировать рекламу на сайте" : "Разрешить рекламу на сайте") {
                                b.toggleSiteBlocking()
                            }
                        }
                    }
                }
            } label: { Image(systemName: "ellipsis.circle") }
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
    }
}

struct HomeView: View {
    @ObservedObject var library = Library.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 8) {
                    Image("Logo").resizable().frame(width: 72, height: 72).clipShape(RoundedRectangle(cornerRadius: 16))
                    Text("Прямые ссылки с файлообменников — сразу на PS4").font(.footnote).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity)
                HStack {
                    Text("Избранное").font(.headline)
                    Spacer()
                    Button("Добавить") { library.edit(nil) }
                }
                if library.favorites.isEmpty {
                    Text("Пока пусто. Откройте сайт и нажмите звёздочку.").foregroundStyle(.secondary)
                }
                FavoritesGrid()
                Text("Как это работает").font(.headline)
                Text("1. Откройте страницу файла на любом файлообменнике.")
                Text("2. Пройдите шаги сайта и нажмите его кнопку скачивания.")
                Text("3. Прямая ссылка поймана. Нажмите «На PS4», и приставка скачает файл сама.")
            }.padding()
        }
    }
}

/// Долгое нажатие: меню и перетаскивание для порядка.
struct FavoritesGrid: View {
    @EnvironmentObject var b: Browser
    @ObservedObject var library = Library.shared
    var opened: () -> Void = {}

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 90))], spacing: 12) {
            ForEach(library.favorites) { f in
                Button { opened(); b.load(f.url) } label: {
                    VStack {
                        Text(String(f.title.prefix(1)).uppercased()).font(.title2.bold()).foregroundStyle(.white)
                            .frame(width: 52, height: 52).background(Circle().fill(color(cleanHost(f.url))))
                        Text(f.title).font(.caption).lineLimit(1)
                        Text(cleanHost(f.url)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .draggable(f.id)
                .dropDestination(for: String.self) { items, _ in move(items.first, to: f) }
                .contextMenu {
                    Button("Открыть в новой вкладке") { opened(); b.newTab(url: f.url) }
                    Button("Изменить") { library.edit(f) }
                    Button("Выше") { shift(f, -1) }
                    Button("Ниже") { shift(f, 1) }
                    Button("Удалить", role: .destructive) { library.remove(f) }
                }
            }
        }
    }

    private func move(_ id: String?, to target: Favorite) -> Bool {
        guard let from = library.favorites.firstIndex(where: { $0.id == id }),
              let to = library.favorites.firstIndex(of: target) else { return false }
        let item = library.favorites.remove(at: from)
        library.favorites.insert(item, at: to)
        return true
    }

    private func shift(_ f: Favorite, _ by: Int) {
        guard let i = library.favorites.firstIndex(of: f), library.favorites.indices.contains(i + by) else { return }
        library.favorites.swapAt(i, i + by)
    }
}

func color(_ text: String) -> Color {
    let colors: [Color] = [.indigo, .teal, .orange, .pink, .purple, .blue, .green, .brown]
    return colors[text.unicodeScalars.reduce(0) { $0 + Int($1.value) } % colors.count]
}

struct TabsView: View {
    @EnvironmentObject var b: Browser

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    ForEach(b.tabs) { t in card(t) }
                }.padding()
            }
            .navigationTitle("Вкладки · \(b.tabs.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть все", role: .destructive) { b.closeAll() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Новая") { b.newTab(); b.switcher = false }
                }
            }
        }
    }

    private func title(_ t: BTab) -> String {
        let name = t.home ? "Главная" : t.title ?? cleanHost(t.url ?? "")
        return t.incognito ? "Инкогнито · " + name : name
    }

    private func card(_ t: BTab) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title(t)).font(.caption).lineLimit(1)
                Spacer()
                Button { b.close(t, undo: true) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
            }
            ZStack {
                Color(.secondarySystemBackground)
                if !t.home, let image = t.thumb {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 150, maxHeight: 150, alignment: .top)
                } else {
                    Image(systemName: t.incognito ? "eyeglasses" : "globe").font(.largeTitle)
                }
            }
            .frame(height: 150).clipped().cornerRadius(8)
        }
        .padding(6)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(t.id == b.current ? Color.accentColor : Color.clear, lineWidth: 3))
        .contentShape(Rectangle())
        .onTapGesture { b.select(t.id); b.switcher = false }
        .draggable(t.id)
        .dropDestination(for: String.self) { items, _ in
            guard let from = b.tabs.firstIndex(where: { $0.id == items.first }),
                  let to = b.tabs.firstIndex(where: { $0.id == t.id }) else { return false }
            let moved = b.tabs.remove(at: from)
            b.tabs.insert(moved, at: to)
            return true
        }
    }
}
