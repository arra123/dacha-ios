import SwiftUI
import WebKit

/// Система будит приложение, когда фоновая загрузка закончилась.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        if !isUITest { Uploader.shared.start() }
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == Uploader.identifier { Uploader.shared.events(completionHandler) } else { completionHandler() }
    }
}

@main
struct DachaApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var account = Account()
    @StateObject private var outbox = Outbox()
    @StateObject private var drafts = Drafts()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if account.invite == nil { EnterScreen() } else { HomeScreen() }
            }
            .environmentObject(account)
            .environmentObject(outbox)
            .environmentObject(drafts)
            .tint(.black)
            .preferredColorScheme(.light)
            // пока приложение открыто, раз в 30 секунд отправляем очередь и спрашиваем ответы
            .task(id: phase) {
                guard phase == .active else { return }
                while !Task.isCancelled {
                    Task {
                        await drafts.finishAll(outbox: outbox)
                        await outbox.flush(account)
                        drafts.clean(outbox)
                        await outbox.refresh(account)
                    }
                    try? await Task.sleep(for: .seconds(30))
                }
            }
        }
    }
}

struct EnterScreen: View {
    @EnvironmentObject private var account: Account
    @State private var name = ""
    @State private var link = ""
    @State private var error = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Spacer()
            Text("Дача").font(.system(size: 44, weight: .bold))
            Group {
                TextField("Имя", text: $name).textContentType(.givenName)
                SecureField("Ссылка-приглашение", text: $link)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            .padding(.horizontal, 16).frame(height: 56)
            .background(Color(white: 0.95), in: RoundedRectangle(cornerRadius: 14))
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            Button(busy ? "Вхожу…" : "Войти") {
                busy = true
                error = ""
                Task {
                    defer { busy = false }
                    do { try await account.enter(link: link, name: name) } catch {
                        self.error = error is URLError ? "Нет связи с сервером" : error.localizedDescription
                    }
                }
            }
            .buttonStyle(BigButton())
            .disabled(busy || name.isEmpty || link.isEmpty).opacity(name.isEmpty || link.isEmpty ? 0.4 : 1)
            Spacer()
            Spacer()
        }
        .padding(24)
        .onAppear { name = account.name }
    }
}

struct HomeScreen: View {
    enum Capture: String, Identifiable {
        case room, outside
        var id: String { rawValue }
    }

    @EnvironmentObject private var drafts: Drafts
    @EnvironmentObject private var outbox: Outbox
    @EnvironmentObject private var account: Account
    @State private var capture: Capture?
    @State private var path: [String] = []
    @State private var settings = false
    @State private var house = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(spacing: 12) {
                    Button { house = true } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "house.fill").font(.title2).frame(width: 52, height: 52)
                                .background(Color(white: 0.93), in: RoundedRectangle(cornerRadius: 14))
                            Text("Весь дом").font(.title3.bold())
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 18))
                    }
                    .accessibilityIdentifier("house")
                    ForEach(drafts.all) { draft in
                        NavigationLink(value: draft.id) { RoomCard(draft: draft) }
                    }
                    if drafts.all.isEmpty {
                        Text("Съёмок пока нет").foregroundStyle(.secondary).padding(.top, 60)
                    }
                }
                .buttonStyle(.plain).padding(16)
            }
            .background(Color(white: 0.955))
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .navigationTitle("Дача")
            .toolbar {
                Button { settings = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("Настройки")
            }
            .navigationDestination(for: String.self) { RoomScreen(id: $0) }
            .navigationDestination(isPresented: $house) { ModelScreen() }
            .safeAreaInset(edge: .bottom) {
                Group {
                    if Device.canScan {
                        VStack(spacing: 8) {
                            Button { capture = .outside } label: { Label("Снять участок", systemImage: "video.fill") }
                                .buttonStyle(BigButton())
                            Button { capture = .room } label: { Label("Снять комнату", systemImage: "viewfinder") }
                                .buttonStyle(BigButton())
                        }
                    } else {
                        Text("На этом iPhone нет лидара: снимать нельзя, но дом и комнаты можно смотреть")
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10).frame(maxWidth: .infinity).background(Color(white: 0.955))
            }
        }
        .fullScreenCover(item: $capture) { kind in
            switch kind {
            case .room: RoomScanScreen(saved: open)
            case .outside: MeshScanScreen(saved: open)
            }
        }
        // dacha://plot и dacha://room: съёмка с главной страницы сайта. Других действий по ссылке нет
        .onOpenURL { url in
            guard url.scheme == "dacha", Device.canScan, capture == nil else { return }
            settings = false
            if url.host == "plot" { capture = .outside } else if url.host == "room" { capture = .room }
        }
        .sheet(isPresented: $settings) {
            SettingsScreen()
        }
    }

    /// Съёмка уже на диске: закрываем камеру, собираем и отправляем сами.
    private func open(_ id: String) {
        capture = nil
        path = [id]
        Task {
            await drafts.finish(id, outbox: outbox)
            await outbox.flush(account)
        }
    }
}

struct RoomCard: View {
    let draft: ScanDraft
    @EnvironmentObject private var drafts: Drafts
    @EnvironmentObject private var outbox: Outbox

    private var status: (text: String, color: Color) {
        if drafts.working.contains(draft.id) { return ("Собираю комнату", .blue) }
        if draft.queued != true { return (drafts.errors[draft.id] == nil ? "Нужно собрать" : "Ошибка, нажми и повтори", .red) }
        if let problem = outbox.problem(draft.id) { return (problem, .red) }
        if let sending = outbox.state(draft.id) { return (sending, .blue) }
        if outbox.reals.contains(draft.id) { return ("Готово, можно смотреть как в жизни", .green) }
        if let answer = outbox.answers[draft.id] { return answer.hasPrefix("Нужно переснять") ? ("Нужно переснять", .red) : ("Готово", .green) }
        return ("Отправлено, ждёт обработки", .secondary)
    }

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let image = UIImage(contentsOfFile: drafts.thumb(draft.id).path) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "cube").font(.title).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(white: 0.93))
                }
            }
            .frame(width: 84, height: 84).clipShape(RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 5) {
                Text(draft.title).font(.title3.bold()).lineLimit(2)
                Text(status.text).font(.subheadline).foregroundStyle(status.color).lineLimit(2)
                if let answer = outbox.answers[draft.id], !answer.isEmpty {
                    Text(answer).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
        .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 18))
        .contentShape(Rectangle())
    }
}

struct SettingsScreen: View {
    @EnvironmentObject private var account: Account
    @EnvironmentObject private var outbox: Outbox
    @Environment(\.dismiss) private var dismiss
    @State private var leaving = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink("Редактор и отправка файлов") { ModelScreen(simple: false) }
                }
                if let error = outbox.problems.first {
                    Section("Отправка") {
                        Text(error).foregroundStyle(.red)
                        Button("Повторить") { Task { await outbox.flush(account, now: true) } }
                    }
                }
                Section { Button("Выйти", role: .destructive) { leaving = true } }
            }
            .navigationTitle("Настройки").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Закрыть") { dismiss() } }
            .alert("Выйти?", isPresented: $leaving) {
                Button("Выйти", role: .destructive) {
                    WKWebsiteDataStore.default().removeData(
                        ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
                    account.leave()
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Съёмки останутся на телефоне. Неотправленные правки из редактора удалятся.")
            }
        }
    }
}

struct ModelScreen: View {
    var simple = true
    var real: String?
    @EnvironmentObject private var account: Account
    @State private var attempt = 0
    @State private var problem: String?

    var body: some View {
        if let invite = account.invite {
            ZStack {
                WebModel(invite: invite, name: account.name, simple: simple, real: real) { problem = $0 }.id(attempt).ignoresSafeArea(edges: .bottom)
                if let problem {
                    VStack(spacing: 16) {
                        Text(problem).multilineTextAlignment(.center)
                        Button("Повторить") {
                            self.problem = nil
                            attempt += 1
                        }
                        .buttonStyle(BigButton()).frame(maxWidth: 260)
                    }
                    .padding().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.systemBackground))
                }
            }
            .navigationTitle(simple ? "Дом" : "Редактор").navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Модель крутят пальцем, поэтому движение вбок не должно закрывать экран. Назад ведёт кнопка сверху.
final class StillWebView: WKWebView {
    private weak var nav: UINavigationController?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            var next: UIResponder? = self
            while let r = next, !(r is UINavigationController) { next = (r as? UIViewController)?.navigationController ?? r.next }
            nav = next as? UINavigationController
        }
        swipe(window == nil)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil { swipe(false) }   // SwiftUI может включить жест снова
    }

    private func swipe(_ on: Bool) {
        nav?.interactivePopGestureRecognizer?.isEnabled = on
        if #available(iOS 26.0, *) { nav?.interactiveContentPopGestureRecognizer?.isEnabled = on }
    }
}

/// Та же модель, что на сайте. Чужие адреса внутри приложения не открываем.
struct WebModel: UIViewRepresentable {
    let invite: Invite
    let name: String
    let simple: Bool
    let real: String?
    let failed: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(page: invite.webURL(simple: simple, real: real), invite: invite, failed: failed) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        if let data = try? JSONEncoder().encode(name), let json = String(data: data, encoding: .utf8) {
            config.userContentController.addUserScript(WKUserScript(
                source: "localStorage.setItem('dacha.name', \(json))", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let web = StillWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.main = web
        context.coordinator.watch()
        web.load(URLRequest(url: context.coordinator.page))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let page: URL
        let invite: Invite
        let failed: (String) -> Void
        weak var main: WKWebView?
        private var crashes = 0
        private var opened = false
        private var files: [ObjectIdentifier: URL] = [:]

        init(page: URL, invite: Invite, failed: @escaping (String) -> Void) {
            self.page = page
            self.invite = invite
            self.failed = failed
        }

        /// Если за 20 секунд страница не открылась, не оставляем белый экран.
        func watch() {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(isUITest ? 4 : 20))
                guard let self, !self.opened, self.main != nil else { return }
                self.main?.stopLoading()
                self.failed("Модель не открылась. Проверь связь.")
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            if webView === main { opened = true }
        }

        private func ours(_ url: URL?) -> Bool {
            url?.host == invite.base.host && url?.scheme == invite.base.scheme && url?.port == invite.base.port
        }

        private var top: UIViewController? {
            var page = main?.window?.rootViewController
            while let next = page?.presentedViewController, !next.isBeingDismissed { page = next }
            return page
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(ours(action.request.url) ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(response.canShowMIMEType ? .allow : .download)
        }

        /// Фото и файлы открываются поверх модели, с тем же входом.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard ours(action.request.url), let top else { return nil }
            let child = WKWebView(frame: .zero, configuration: configuration)
            child.navigationDelegate = self
            let page = UIViewController()
            page.view = child
            page.navigationItem.rightBarButtonItem = UIBarButtonItem(
                systemItem: .done, primaryAction: UIAction { [weak page] _ in page?.dismiss(animated: true) })
            top.present(UINavigationController(rootViewController: page), animated: true)
            return child
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            report(webView, error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            report(webView, error)
        }

        private func report(_ webView: WKWebView, _ error: any Error) {
            let e = error as NSError
            let stopped = e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled
            // 102: страница стала загрузкой файла или адрес отклонён, это не сбой
            let replaced = e.domain == "WebKitErrorDomain" && e.code == 102
            if webView === main, !stopped, !replaced { failed("Модель не открылась. Проверь связь.") }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard webView === main else { return }
            crashes += 1
            // одна попытка: тяжёлый скан иначе перезапускал бы страницу без конца
            if crashes == 1 { webView.load(URLRequest(url: page)) } else {
                failed("Модели не хватило памяти телефона. Открой её на компьютере.")
            }
        }

        // MARK: файлы, которые WebKit не показывает

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                      completionHandler: @escaping (URL?) -> Void) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(newID(), isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent((suggestedFilename as NSString).lastPathComponent)
            files[ObjectIdentifier(download)] = url
            completionHandler(url)
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let url = files.removeValue(forKey: ObjectIdentifier(download)), let top else { return }
            top.present(UIActivityViewController(activityItems: [url], applicationActivities: nil), animated: true)
        }

        func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
            files[ObjectIdentifier(download)] = nil
            let alert = UIAlertController(title: "Файл не скачался", message: nil, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Понятно", style: .default))
            top?.present(alert, animated: true)
        }
    }
}
