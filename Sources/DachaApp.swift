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
    @State private var tasks = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 10) {
                    Button { house = true } label: { HouseCard(image: outbox.house) }
                        .accessibilityIdentifier("house").accessibilityLabel("Весь дом")
                    Button { tasks = true } label: {
                        HStack(spacing: 12) {
                            Text("Задания").font(.headline)
                            Spacer()
                            if outbox.tasks > 0 {
                                Text("\(outbox.tasks)").font(.headline).foregroundStyle(.white).monospacedDigit()
                                    .padding(.horizontal, 10).frame(minWidth: 32, minHeight: 32).background(.black, in: Capsule())
                            }
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16).frame(minHeight: 58).background(Color(white: 0.95), in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("tasks").accessibilityLabel(outbox.tasks > 0 ? "Задания, новых: \(outbox.tasks)" : "Задания")
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                        ForEach(drafts.all) { draft in
                            NavigationLink(value: draft.id) { RoomCard(draft: draft) }
                        }
                    }
                }
                .buttonStyle(.plain).padding(.horizontal, 16).padding(.bottom, 16)
            }
            .background(.white)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .navigationTitle("Дача")
            .toolbar {
                Button { settings = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("Настройки")
            }
            .navigationDestination(for: String.self) { RoomScreen(id: $0) }
            .navigationDestination(isPresented: $house) { ModelScreen() }
            .navigationDestination(isPresented: $tasks) { ModelScreen(tasks: true) }
            .onChange(of: tasks) { _, open in
                if !open { Task { await outbox.flush(account) } }   // вернулись с заданий: обновляем число
            }
            .safeAreaInset(edge: .bottom) {
                Group {
                    if Device.canScan {
                        HStack(spacing: 10) {
                            Button { capture = .room } label: { Text("Снять комнату").lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal, 6) }
                                .buttonStyle(BigButton())
                            Button { capture = .outside } label: { Text("Снять участок").lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal, 6) }
                                .buttonStyle(BigButton())
                        }
                    } else {
                        Text("На этом iPhone нет лидара: снимать нельзя, но дом и комнаты можно смотреть")
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10).frame(maxWidth: .infinity).background(.white)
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

/// Большой вид дома. Пока картинки нет, карточка всё равно открывает дом.
struct HouseCard: View {
    let image: UIImage?

    var body: some View {
        Color(white: 0.93)
            .frame(height: 250)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() } else {
                    Image(systemName: "house.fill").font(.system(size: 54)).foregroundStyle(Color(white: 0.72))
                }
            }
            .overlay(alignment: .bottomLeading) { CardTitle(text: "Дом", big: true) }
            .clipShape(RoundedRectangle(cornerRadius: 12)).contentShape(Rectangle())
    }
}

/// Подпись поверх фото: тёмная подложка, чтобы читалась на любом снимке.
struct CardTitle: View {
    let text: String
    var big = false

    var body: some View {
        Text(text).font(big ? .title2.bold() : .headline).foregroundStyle(.white).lineLimit(2).minimumScaleFactor(0.8)
            .multilineTextAlignment(.leading).padding(12).padding(.top, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
    }
}

struct RoomCard: View {
    let draft: ScanDraft
    @EnvironmentObject private var drafts: Drafts
    @EnvironmentObject private var outbox: Outbox

    /// Пишем, только когда съёмка ещё в работе или нужно что-то сделать. Готовая говорит сама за себя.
    private var status: (text: String, bad: Bool)? {
        if drafts.working.contains(draft.id) { return ("Собираю", false) }
        if draft.queued != true { return (drafts.errors[draft.id] == nil ? "Нужно собрать" : "Ошибка", true) }
        if let problem = outbox.problem(draft.id) { return (problem, true) }
        if let sending = outbox.state(draft.id) { return (sending, false) }
        if outbox.reals.contains(draft.id) || outbox.rooms.contains(draft.id) { return nil }
        if let answer = outbox.answers[draft.id] { return answer.hasPrefix("Нужно переснять") ? ("Нужно переснять", true) : nil }
        return ("Сохранено на сервере", false)
    }

    var body: some View {
        Color(white: 0.93)
            .frame(height: 176)
            .overlay {
                if let image = UIImage(contentsOfFile: drafts.thumb(draft.id).path) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else { Image(systemName: "cube").font(.largeTitle).foregroundStyle(Color(white: 0.72)) }
            }
            .overlay(alignment: .bottomLeading) { CardTitle(text: outbox.names[draft.id] ?? draft.title) }
            .overlay(alignment: .topLeading) {
                if let status {
                    Text(status.text).font(.footnote.bold()).foregroundStyle(status.bad ? .white : .black).lineLimit(2)
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(status.bad ? Color.red : Color.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 7)).padding(8)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12)).contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([outbox.names[draft.id] ?? draft.title, status?.text].compactMap { $0 }.joined(separator: ", "))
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
    var tasks = false
    var real: String?
    @EnvironmentObject private var account: Account
    @State private var attempt = 0
    @State private var problem: String?
    @StateObject private var page = WebPage()
    @Environment(\.dismiss) private var dismiss
    /// Дом и план открываются во весь экран, задания и редактор остаются с обычной шапкой.
    private var full: Bool { simple && !tasks }

    var body: some View {
        if let invite = account.invite {
            ZStack {
                WebModel(invite: invite, name: account.name, simple: simple, real: real, tasks: tasks, page: page) { problem = $0 }
                    .id(attempt).ignoresSafeArea(edges: full ? .all : .bottom)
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
            .navigationTitle(tasks ? "Задания" : simple ? "Дом" : "Редактор").navigationBarTitleDisplayMode(.inline)
            .toolbar(full ? .hidden : .automatic, for: .navigationBar)
            .overlay(alignment: .topLeading) {
                if full { MapButton(icon: "chevron.left", label: "Назад") { page.back { dismiss() } }.padding(.leading, 16).padding(.top, 8) }
            }
        }
    }
}

/// Кнопка «назад» живёт в приложении: выйти можно, даже если страница не загрузилась или зависла.
@MainActor
final class WebPage: ObservableObject {
    weak var web: WKWebView?
    private var asking = false

    /// Сначала страница сама возвращается на шаг: из комнаты в дом, из дома на участок. Если дальше некуда или ответа нет, закрываем экран.
    func back(close: @escaping () -> Void) {
        guard let web, !asking else { return close() }   // второе нажатие, пока страница молчит, закрывает сразу
        asking = true
        var answered = false
        let finish: @MainActor (Bool) -> Void = { [weak self] handled in
            guard !answered else { return }
            answered = true
            self?.asking = false
            if !handled { close() }
        }
        web.evaluateJavaScript("!!(window.dachaBack && window.dachaBack())") { value, _ in
            let handled = value as? Bool ?? false
            Task { @MainActor in finish(handled) }
        }
        Task {
            try? await Task.sleep(for: .seconds(1))
            finish(false)
        }
    }
}

/// Круглая кнопка поверх карты: тёмное стекло, как в шапках tito. Подложка нужна, чтобы значок читался на любом фоне.
struct MapCircle: View {
    let icon: String

    var body: some View {
        Image(systemName: icon).font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .background(Color(red: 0.09, green: 0.1, blue: 0.11).opacity(0.72), in: Circle())
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
            .environment(\.colorScheme, .dark).contentShape(Circle())
    }
}

/// При нажатии кнопка чуть уменьшается.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

struct MapButton: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { MapCircle(icon: icon) }.buttonStyle(PressStyle()).accessibilityLabel(label)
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
    var tasks = false
    var page: WebPage?
    let failed: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(page: tasks ? invite.tasksURL : invite.webURL(simple: simple, real: real), invite: invite, failed: failed) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        if let data = try? JSONEncoder().encode(name), let json = String(data: data, encoding: .utf8) {
            config.userContentController.addUserScript(WKUserScript(
                source: "localStorage.setItem('dacha.name', \(json))", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let web = StillWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.scrollView.isScrollEnabled = tasks   // задания это обычный длинный список, модель крутят пальцем
        web.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.main = web
        page?.web = web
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
            // «Снять» в заданиях. Открываем только по нажатию и только свои две съёмки
            if let url = action.request.url, url.scheme == "dacha", ["room", "plot"].contains(url.host ?? ""), ours(webView.url) {
                UIApplication.shared.open(url)
                return decisionHandler(.cancel)
            }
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
