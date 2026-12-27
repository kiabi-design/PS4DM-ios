import SwiftUI

private var console: PS4 {
    PS4(address: UserDefaults.standard.string(forKey: "address") ?? "",
        code: UserDefaults.standard.string(forKey: "code") ?? "")
}

struct LinksView: View {
    @EnvironmentObject var b: Browser
    @AppStorage("dir") private var dir = "/data"
    @AppStorage("install") private var install = false
    @AppStorage("delete") private var deleteArchive = false
    @AppStorage("torbox") private var torbox = false
    @AppStorage("connections") private var connections = 0
    @State private var password = ""
    @State private var manual = ""
    @State private var sha = ""
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Параметры отправки") {
                    TextField("Папка на PS4", text: $dir)
                    Stepper(connections == 0 ? "Соединения: авто" : "Соединения: \(connections)", value: $connections, in: 0...16)
                    Toggle("Распаковать и установить", isOn: $install)
                    if install {
                        SecureField("Пароль архива", text: $password)
                        Toggle("Удалить архив после", isOn: $deleteArchive)
                    }
                    Toggle("Через TorBox", isOn: $torbox)
                    if !torbox {
                        TextField("SHA-256 (необязательно)", text: $sha)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                }
                Section("Ссылки") {
                    TextField("Вставить ссылку вручную", text: $manual)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit {
                            if manual.lowercased().hasPrefix("http") { b.links.insert(Link(url: manual), at: 0); manual = "" }
                        }
                    ForEach(b.links) { link in
                        HStack {
                            Text(link.url).font(.footnote).lineLimit(2)
                            Spacer()
                            Button("На PS4") { send(link) }.buttonStyle(.borderedProminent)
                        }
                    }.onDelete { b.links.remove(atOffsets: $0) }
                }
            }
            .navigationTitle("Ссылки")
            .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {}
        }
    }

    private func send(_ link: Link) {
        var body: [String: Any] = [torbox ? "link" : "url": link.url, "dir": dir]
        if connections > 0 { body["connections"] = connections }
        if !torbox {
            if !sha.isEmpty { body["sha256"] = sha }
            if let v = link.page { body["referer"] = v }
            if let v = link.agent { body["agent"] = v }
            if let v = link.cookie, !v.isEmpty, v.utf8.count < 4000 { body["cookie"] = v }
        }
        if install {
            body["after"] = true
            if !password.isEmpty { body["after_pw"] = password }
            if deleteArchive { body["after_del"] = true }
        }
        Task {
            do {
                try await console.call(torbox ? "/api/torbox" : "/api/downloads", method: "POST", body: body)
                message = "Отправлено на PS4"
            } catch { message = error.localizedDescription }
        }
    }
}

struct SettingsView: View {
    @AppStorage("address") private var address = ""
    @AppStorage("code") private var code = ""
    @State private var status = ""

    var body: some View {
        NavigationStack {
            Form {
                Image("Logo").resizable().frame(width: 96, height: 96).clipShape(RoundedRectangle(cornerRadius: 21))
                    .frame(maxWidth: .infinity).listRowBackground(Color.clear)
                TextField("Адрес PS4, например 192.168.1.80", text: $address).keyboardType(.numbersAndPunctuation)
                TextField("Код с телевизора", text: $code).keyboardType(.numberPad)
                Button("Найти PS4") {
                    status = "Поиск..."
                    Task {
                        if let host = await PS4.find() { address = host; status = "Найдена: \(host)" }
                        else { status = "Не найдена. Проверьте Wi-Fi и разрешение «Локальная сеть»." }
                    }
                }
                Button("Проверить связь") {
                    Task {
                        do {
                            let v = try await console.call("/api/state")["version"] as? String ?? "?"
                            status = "Связь есть, PS4DM \(v)"
                        } catch { status = error.localizedDescription }
                    }
                }
                Text(status)
            }.navigationTitle("Подключение")
        }
    }
}
