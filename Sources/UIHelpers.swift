import SwiftUI
import UIKit

@MainActor func keyWindow() -> UIWindow? {
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .flatMap { $0.windows }.first { $0.isKeyWindow }
}

@MainActor func topController() -> UIViewController? {
    var vc = keyWindow()?.rootViewController
    while let next = vc?.presentedViewController, !next.isBeingDismissed { vc = next }
    return vc
}

struct Choice {
    var title: String
    var style: UIAlertAction.Style = .default
    var run: ([String]) -> Void = { _ in }
}

struct Field {
    var hint: String
    var value = ""
    var secure = false
}

/// Окно поверх любого экрана. Если другое окно уже открыто, ждёт своей очереди.
@MainActor func ask(_ title: String?, _ message: String? = nil, fields: [Field] = [], _ choices: [Choice]) {
    guard let top = topController(), !(top is UIAlertController) else {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            ask(title, message, fields: fields, choices)
        }
        return
    }
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    for f in fields {
        alert.addTextField { t in
            t.placeholder = f.hint
            t.text = f.value
            t.isSecureTextEntry = f.secure
            t.autocapitalizationType = .none
            t.autocorrectionType = .no
        }
    }
    for c in choices {
        alert.addAction(UIAlertAction(title: c.title, style: c.style) { [weak alert] _ in
            c.run(alert?.textFields?.map { $0.text ?? "" } ?? [])
        })
    }
    top.present(alert, animated: true)
}

@MainActor func confirm(_ message: String, yes: String, destructive: Bool = true, _ run: @escaping () -> Void) {
    ask(nil, message, [Choice(title: yes, style: destructive ? .destructive : .default) { _ in run() },
                       Choice(title: "Отмена", style: .cancel)])
}

/// Короткое сообщение внизу экрана, при необходимости с кнопкой.
@MainActor func toast(_ text: String, action: String? = nil, _ run: @escaping () -> Void = {}) {
    guard let window = keyWindow() else { return }
    window.viewWithTag(777)?.removeFromSuperview()
    var config = UIButton.Configuration.filled()
    config.title = action.map { "\(text)\n\($0) ›" } ?? text
    config.baseBackgroundColor = .secondarySystemBackground
    config.baseForegroundColor = .label
    config.cornerStyle = .large
    config.titleAlignment = .center
    let button = UIButton(configuration: config)
    button.tag = 777
    button.layer.shadowOpacity = 0.25
    button.layer.shadowRadius = 8
    button.translatesAutoresizingMaskIntoConstraints = false
    button.addAction(UIAction { [weak button] _ in
        button?.removeFromSuperview()
        run()
    }, for: .touchUpInside)
    window.addSubview(button)
    NSLayoutConstraint.activate([
        button.centerXAnchor.constraint(equalTo: window.centerXAnchor),
        button.widthAnchor.constraint(lessThanOrEqualTo: window.widthAnchor, constant: -32),
        button.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -110)
    ])
    DispatchQueue.main.asyncAfter(deadline: .now() + (action == nil ? 2.5 : 6)) { [weak button] in
        button?.removeFromSuperview()
    }
}

@MainActor func share(_ items: [Any]) {
    guard let top = topController() else { return }
    let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
    vc.popoverPresentationController?.sourceView = top.view
    vc.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
    top.present(vc, animated: true)
}

func sizeText(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

func agoText(_ milliseconds: Double) -> String {
    let date = Date(timeIntervalSince1970: milliseconds / 1000)
    if Date().timeIntervalSince(date) < 60 { return "только что" }
    let f = RelativeDateTimeFormatter()
    f.locale = Locale(identifier: "ru")
    return f.localizedString(for: date, relativeTo: Date())
}

func nowMs() -> Double { (Date().timeIntervalSince1970 * 1000).rounded() }
