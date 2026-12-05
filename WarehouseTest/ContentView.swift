@preconcurrency import AVFoundation
import SwiftUI
import UserNotifications
struct ContentView: View {
    @AppStorage("serverAddress") private var address = "192.168.50.193"
    @State private var status = "Подключи iPhone и Mac к одной сети."
    @State private var checking = false
    @State private var task: Placement?
    @State private var taskMessage = ""
    @State private var updating = false
    @State private var scanning = false
    @State private var voice = VoiceLookup()
    @State private var scannedCode: String?
    @State private var scannedCell: String?
    @State private var newTaskNotice = false
    @AppStorage("lastAnnouncedTaskID") private var lastAnnouncedTaskID = 0

    private let graphite = Color(red: 0.13, green: 0.12, blue: 0.10)
    private let gold = Color(red: 1.0, green: 0.85, blue: 0.44)
    @Environment(\.colorScheme) private var colorScheme
    private var accent: Color {
        colorScheme == .dark ? gold : Color(red: 0.44, green: 0.29, blue: 0.03)
    }

    private enum MobileTab { case tasks, scanner }
    private enum ScanMode { case identify, assignment, move }
    @State private var tab: MobileTab = .tasks
    @State private var scanMode: ScanMode = .identify
    @State private var scanResult = ""
    @State private var showSettings = false
    @State private var serverPassword = ""

    @State private var moving = false
    @State private var catalog: ScanCatalog?
    @State private var origin = ""
    @State private var target = ""
    @State private var item: ScanCatalog.Product?
    @State private var moveCode = ""
    @State private var amount = "1"
    @State private var scannedOrigin: String?
    @State private var taskCandidate = ""
    @State private var moveCandidate = ""
    @State private var manual = ""
    @State private var nextMoveRetry = Date.distantPast
    @State private var saving = false
    @AppStorage("pendingMobileMove") private var pendingMove = Data()
    @AppStorage("pendingMobileMoveServer") private var pendingServer = ""

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                tasksScreen
                    .navigationTitle("Задания")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { showSettings = true } label: {
                                Label("Настройки", systemImage: "gearshape")
                            }
                        }
                    }
            }
            .tabItem { Label("Задания", systemImage: "checklist") }
            .tag(MobileTab.tasks)

            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        panel("Результат", icon: "qrcode.viewfinder") {
                            Text(scanResult.isEmpty ? "Наведи камеру на код товара или ячейки." : scanResult)
                                .font(scanResult.isEmpty ? .subheadline : .title3)
                                .textSelection(.enabled)
                        }
                        if (moving || !pendingMove.isEmpty) && scanMode != .assignment {
                            moveControls
                        } else {
                        Button {
                            Task { await openScanner(mode: scanMode) }
                        } label: {
                            Label("Открыть камеру", systemImage: "camera.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(WarehouseActionStyle(gold: gold, ink: graphite))
                        if scanMode == .identify {
                            Button("Переместить товар") { Task { await startMove() } }
                        }
                        if scanMode == .assignment, !taskCandidate.isEmpty {
                            Button("Подтвердить " + taskCandidate) {
                                scannedCell = taskCandidate
                                taskCandidate = ""
                                tab = .tasks
                            }
                        }
                        if scanMode != .identify {
                            Button("Вернуться к заданию") {
                                scanMode = .identify
                                tab = .tasks
                            }
                        }
                        }
                    }
                    .padding(18)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle("Сканер")
            }
            .tabItem { Label("Сканер", systemImage: "qrcode.viewfinder") }
            .tag(MobileTab.scanner)
        }
        .onChange(of: tab) { _, selected in
            if selected == .tasks { scanMode = .identify }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                Form {
                    Section("Подключение") {
                        TextField("IP Mac или https://…", text: $address)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Пароль облачного склада", text: $serverPassword)
                        Button("Проверить подключение") { Task { await checkConnection() } }
                            .disabled(checking)
                        Text(status).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("Настройки")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") { showSettings = false }
                    }
                }
            }
        }
        .tint(accent)
        .task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            while !Task.isCancelled {
                if !pendingMove.isEmpty && !saving && Date() >= nextMoveRetry { await submitMove() }
                if !scanning && !voice.listening && !updating { await updateTask(quiet: true) }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .sheet(isPresented: $scanning) {
            ProductScanner { code in
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                scanning = false
                Task { await handleScan(code) }
            } onError: {
                scanning = false
                scanResult = "Не удалось запустить камеру."
            }
            .ignoresSafeArea()
            .overlay(alignment: .bottom) {
                Text(cameraHint).bold().foregroundStyle(.white)
                    .padding().background(.black.opacity(0.8), in: Capsule()).padding(.bottom, 30)
            }
            .overlay(alignment: .topTrailing) {
                Button("Закрыть") { scanning = false }
                    .buttonStyle(WarehouseActionStyle(gold: gold, ink: graphite))
                    .padding()
            }
        }
    }

    private func handleScan(_ code: String) async {
        let mode = scanMode
        let scannedTask = task
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            .replacingOccurrences(of: "А", with: "A").replacingOccurrences(of: "В", with: "B")
        if mode == .move {
            acceptMoveScan(code, address: normalized)
            return
        }
        if mode == .assignment {
            guard let scannedTask, scannedTask.state == "pending" else {
                scanResult = "Задание уже закрыто."
                return
            }
            if let source = scannedTask.source, let destination = scannedTask.destination {
                if scannedOrigin == nil, normalized == source {
                    scannedOrigin = source
                    scanResult = "Исходная ячейка считана. Теперь сканируй товар."
                } else if scannedOrigin != nil, scannedTask.validCodes?.contains(code) == true,
                          let id = scannedTask.id, let url = serverURL("/task/labels/\(id)") {
                    var request = URLRequest(url: url, timeoutInterval: 5)
                    request.httpMethod = "POST"
                    if let (_, response) = try? await send(request, onRetry: {}),
                       (response as? HTTPURLResponse)?.statusCode == 200, task?.id == id {
                        scannedCode = code
                        scanResult = "Товар считан. Сканируй " + destination + "."
                    } else {
                        scanResult = "Не удалось обновить этикетку. Попробуй считать товар ещё раз."
                    }
                } else if scannedCode != nil, normalized == destination {
                    scannedCell = destination
                    scanResult = "Ячейка назначения считана."
                } else {
                    scanResult = scannedOrigin == nil ? "Сканируй исходную ячейку " + source :
                        (scannedCode == nil ? "Сканируй товар из задания." : "Сканируй ячейку " + destination)
                }
                taskMessage = scanResult
                tab = .tasks
                return
            }
            let expected = scannedTask.destination ?? scannedTask.source
            if normalized == expected && scannedTask.requiresScan {
                scannedCell = normalized
                scanResult = "Ячейка " + normalized + " считана."
                tab = .tasks
            } else if normalized == expected {
                taskCandidate = normalized
                scanResult = "Ячейка " + normalized + ". Подтверди адрес."
            } else if scannedTask.validCodes?.contains(code) == true {
                scannedCode = code
                scanResult = (scannedTask.product ?? "Товар") + " · код подтверждён"
                if scannedTask.requiresScan { tab = .tasks }
            } else {
                scanResult = "Этот код не подходит к заданию."
            }
            taskMessage = scanResult
            return
        }
        scanResult = "Ищу код…"
        guard let url = serverURL("/warehouse") else {
            scanResult = "Укажи адрес сервера в настройках."
            return
        }
        do {
            let (data, response) = try await send(URLRequest(url: url, timeoutInterval: 5)) {}
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let catalog = try JSONDecoder().decode(ScanCatalog.self, from: data)
            if let cell = catalog.cells.first(where: { $0.address == normalized }) {
                scanResult = "Ячейка " + cell.address
            } else if let product = catalog.products.first(where: {
                $0.barcode == code || (code == "WAREHOUSE-DEMO-001" && $0.id == "P0001")
            }) {
                scanResult = product.name + " · " + product.sku
            } else {
                scanResult = "Код не найден: " + code
            }
        } catch {
            scanResult = "Считано: " + code + ". Каталог недоступен."
        }
    }

    private struct ScanCatalog: Decodable {
        struct Cell: Decodable { let address: String; let items: [Stock] }
        struct Stock: Decodable { let product_id: String; let quantity: Int }
        struct Product: Decodable {
            let id: String
            let name: String
            let sku: String
            let barcode: String
        }
        let cells: [Cell]
        let products: [Product]
    }

    private var tasksScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    Image(systemName: "shippingbox.fill")
                        .font(.title2.weight(.semibold))
                        .padding(11)
                        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        .padding(.bottom, 6)
                    Text("Склад")
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                    Text("Рабочее место кладовщика")
                        .foregroundStyle(.white.opacity(0.82))
                }
                .foregroundStyle(.white)
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.linearGradient(colors: [graphite, Color(red: 0.27, green: 0.21, blue: 0.11)], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 22))

                if newTaskNotice {
                    panel("Новое задание", icon: "bell.badge.fill") {
                        Text(task?.title ?? "")
                        Button("Понятно") { newTaskNotice = false }
                    }
                }
                panel(nil, icon: "checklist") {
                    if let task, task.state != "absent" {
                        Text(task.product ?? task.title).font(.title2.bold())
                        if let quantity = task.quantity {
                            let route = [task.source, task.destination].compactMap { $0 }.joined(separator: " → ")
                            HStack {
                                Label(route, systemImage: "location")
                                Spacer()
                                Text("\(quantity) ед.").bold()
                            }
                            .font(.subheadline.monospacedDigit())
                            .padding(10)
                            .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                        }
                        if task.state == "pending" {
                            Button {
                                Task { await openScanner(mode: .assignment) }
                            } label: { Label("Сканировать", systemImage: "qrcode.viewfinder") }
                            .buttonStyle(.bordered)
                            if scannedCode != nil {
                                Label("Товар подтверждён", systemImage: "checkmark.circle.fill")
                            }
                            if !task.requiresScan, task.source == nil, scannedCell == nil, let expected = task.destination ?? task.source {
                                Button("Подтвердить вручную · " + expected) {
                                    scannedCell = expected
                                    taskMessage = "Адрес подтверждён вручную."
                                }
                            }
                            if let scannedCell {
                                Label("Ячейка " + scannedCell + " подтверждена", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(accent)
                            }
                            if task.requiresScan {
                                if scannedCell == nil { Text("Отсканируй ячейку отбора").foregroundStyle(.secondary) }
                                if scannedCode == nil { Text("Отсканируй товар").foregroundStyle(.secondary) }
                            }
                            Button(task.requiresScan ? "Подтвердить отбор" : "Подтвердить выполнение") {
                                Task { await updateTask(confirm: true) }
                            }
                            .buttonStyle(WarehouseActionStyle(gold: gold, ink: graphite))
                            .disabled(updating || scannedCell == nil || (task.requiresScan && scannedCode == nil))
                        } else {
                            Label("Выполнено", systemImage: "checkmark.circle.fill").foregroundStyle(accent)
                        }
                    } else {
                        Text("Нет задания").foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await updateTask() }
                    } label: { Label(updating ? "Обновляю…" : "Обновить задание", systemImage: "arrow.clockwise") }
                    .disabled(updating)
                    if !taskMessage.isEmpty { Text(taskMessage).font(.footnote).foregroundStyle(.secondary) }
                }
                panel("Голосовой ввод", icon: "waveform") {
                    Text("«Остатки в ячейке А-1-1» или «Где рис»").foregroundStyle(.secondary)
                    Button {
                        if voice.listening {
                            voice.finish { phrase in Task { await lookup(phrase) } }
                        } else {
                            Task { await voice.start { phrase in Task { await lookup(phrase) } } }
                        }
                    } label: {
                        Label(voice.listening ? "Закончить запись" : "Спросить голосом",
                              systemImage: voice.listening ? "stop.fill" : "mic.fill")
                    }
                    .buttonStyle(.bordered)
                    if !voice.message.isEmpty { Text(voice.message) }
                }
            }
            .padding(18)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private func panel<Content: View>(_ title: String?, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title { Label(title, systemImage: icon).font(.headline).foregroundStyle(accent) }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18).strokeBorder(Color.primary.opacity(0.07))
        }
    }

    private func openScanner(mode: ScanMode) async {
        if mode == .assignment { taskCandidate = "" }
        scanMode = mode
        scanResult = ""
        tab = .scanner
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            scanResult = "Камера недоступна. Проверь разрешение в настройках iPhone."
            return
        }
        scanning = true
    }

    private var cameraHint: String {
        switch scanMode {
        case .identify: "Наведи рамку на код"
        case .assignment: "Сканируй товар или ячейку"
        case .move: origin.isEmpty ? "Сканируй исходную ячейку" : (item == nil ? "Сканируй товар" : "Сканируй конечную ячейку")
        }
    }

    private var available: Int {
        catalog?.cells.first { $0.address == origin }?.items.first { $0.product_id == item?.id }?.quantity ?? 0
    }

    @ViewBuilder private var moveControls: some View {
        if !pendingMove.isEmpty {
            Text("Перемещение отправлено на подтверждение")
            Button("Проверить и повторить отправку") { Task { await submitMove() } }
                .disabled(saving)
        } else {
            if !origin.isEmpty { Text("Откуда · " + origin) }
            if let item {
                Text(item.name + " · " + item.sku).bold()
                Text("Доступно в ячейке: " + String(available) + " шт.")
                TextField("Количество", text: $amount).textFieldStyle(.roundedBorder).keyboardType(.numberPad)
            }
            if target.isEmpty {
                Button(origin.isEmpty ? "Сканировать исходную ячейку" : (item == nil ? "Сканировать товар" : "Сканировать конечную ячейку")) {
                    Task { await openScanner(mode: .move) }
                }
                .buttonStyle(WarehouseActionStyle(gold: gold, ink: graphite, expanded: true))
                if origin.isEmpty || item != nil {
                    if moveCandidate.isEmpty {
                        TextField("Адрес ячейки вручную", text: $manual)
                            .textInputAutocapitalization(.characters).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                    }
                    Button("Подтвердить " + (moveCandidate.isEmpty ? manual : moveCandidate)) {
                        let address = (moveCandidate.isEmpty ? manual : moveCandidate).trimmingCharacters(in: .whitespacesAndNewlines)
                            .uppercased().replacingOccurrences(of: "А", with: "A").replacingOccurrences(of: "В", with: "B")
                        guard catalog?.cells.contains(where: { $0.address == address }) == true, address != origin else {
                            scanResult = "Проверь адрес. Для перемещения нужны две разные ячейки."
                            return
                        }
                        if origin.isEmpty { origin = address } else { target = address }
                        moveCandidate = ""
                        manual = ""
                        scanResult = target.isEmpty ? "Теперь сканируй товар." : "Проверь перемещение."
                    }
                    .buttonStyle(WarehouseActionStyle(gold: gold, ink: graphite, expanded: true))
                    .disabled(moveCandidate.isEmpty && manual.isEmpty)
                }
            } else {
                Text(origin + " → " + target).font(.title2.bold())
                Button("Переместить " + amount + " шт.") { Task { await submitMove() } }
                    .buttonStyle(WarehouseActionStyle(gold: gold, ink: graphite, expanded: true))
                    .disabled((Int(amount) ?? 0) <= 0 || (Int(amount) ?? Int.max) > available || saving)
            }
            Button("Отменить перемещение") { moving = false; scanMode = .identify; scanResult = "" }
        }
    }

    private func startMove() async {
        guard let url = serverURL("/warehouse") else { scanResult = "Проверь адрес сервера."; return }
        do {
            let (data, response) = try await send(URLRequest(url: url, timeoutInterval: 6)) {}
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            catalog = try JSONDecoder().decode(ScanCatalog.self, from: data)
            origin = ""
            target = ""
            moveCandidate = ""
            manual = ""
            item = nil
            amount = "1"
            moving = true
            scanMode = .move
            scanResult = "Выбери исходную ячейку."
        } catch { scanResult = "Не удалось загрузить склад. Проверь подключение." }
    }

    private func acceptMoveScan(_ code: String, address: String) {
        if origin.isEmpty || item != nil {
            guard catalog?.cells.contains(where: { $0.address == address }) == true, address != origin else {
                scanResult = "Эта ячейка не подходит."
                return
            }
            moveCandidate = address
            scanResult = "Считана ячейка " + address
        } else {
            guard let found = catalog?.products.first(where: { $0.barcode == code || ($0.id == "P0001" && code == "WAREHOUSE-DEMO-001") }) else {
                scanResult = "Код товара не найден."
                return
            }
            guard catalog?.cells.first(where: { $0.address == origin })?.items.contains(where: { $0.product_id == found.id && $0.quantity > 0 }) == true else {
                scanResult = found.name + " отсутствует в " + origin
                return
            }
            item = found
            moveCode = code
            scanResult = "Считан товар · " + found.name
        }
    }

    private func submitMove() async {
        guard !saving, let url = serverURL("/move") else { return }
        nextMoveRetry = Date().addingTimeInterval(20)
        saving = true
        defer { saving = false }
        do {
            if pendingMove.isEmpty {
                guard let item, let quantity = Int(amount), quantity > 0, quantity <= available else { return }
                let fields: [String: Any] = ["product_id": item.id, "code": moveCode, "source": origin,
                    "destination": target, "quantity": quantity, "request_id": UUID().uuidString]
                pendingServer = url.absoluteString
                pendingMove = try JSONSerialization.data(withJSONObject: fields)
            }
            guard url.absoluteString == pendingServer else { scanResult = "Верни адрес сервера, на который отправлено перемещение."; return }
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.httpMethod = "POST"
            request.httpBody = pendingMove
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await send(request) {}
            struct Receipt: Decodable { let id: Int?; let error: String? }
            let receipt = try JSONDecoder().decode(Receipt.self, from: data)
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 409, let error = receipt.error {
                pendingMove = Data()
                await startMove()
                scanResult = error
                return
            }
            guard status == 200, let id = receipt.id else { throw URLError(.badServerResponse) }
            pendingMove = Data()
            moving = false
            scanMode = .identify
            scanResult = "Перемещение №" + String(id) + " выполнено."
        } catch { scanResult = "Ожидаем ответ склада. Повторим автоматически." }
    }

    private func send(_ original: URLRequest, onRetry: () -> Void) async throws -> (Data, URLResponse) {
        var request = original
        if request.url?.scheme == "https", !serverPassword.isEmpty {
            let encoded = Data(("warehouse:" + serverPassword).utf8).base64EncodedString()
            request.setValue("Basic " + encoded, forHTTPHeaderField: "Authorization")
        }
        do {
            return try await URLSession.shared.data(for: request)
        } catch let error as URLError where request.httpMethod == "GET" && [
            URLError.Code.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost
        ].contains(error.code) {
            onRetry()
            try await Task.sleep(for: .seconds(1))
            return try await URLSession.shared.data(for: request)
        }
    }

    private func serverURL(_ path: String, query: [URLQueryItem] = []) -> URL? {
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = IPv4AddressIsValid(input) ? "http://\(input):8765" : input
        guard var components = URLComponents(string: base),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.scheme == "https" || IPv4AddressIsValid(input) else { return nil }
        let prefix = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = prefix + path
        components.queryItems = query.isEmpty ? nil : query
        return components.url
    }

    private func lookup(_ phrase: String) async {
        let spoken = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = spoken.range(of: #"^где\s+(?:товар\s+)?"#, options: [.regularExpression, .caseInsensitive]) {
            await locateProduct(String(spoken[match.upperBound...]))
            return
        }
        guard let cell = VoiceLookup.cellAddress(in: phrase) else {
            voice.say("Не распознал адрес. Скажи: остатки в ячейке А один один.")
            return
        }
        guard let url = serverURL("/balance", query: [.init(name: "address", value: cell)]) else {
            voice.message = "Укажи IP Mac или HTTPS-адрес сервера."
            return
        }
        do {
            let (data, response) = try await send(URLRequest(url: url, timeoutInterval: 5)) {
                voice.message = "Повторяю запрос остатков…"
            }
            guard let http = response as? HTTPURLResponse,
                  [200, 404].contains(http.statusCode) else {
                voice.say("Сервер не смог загрузить остатки.")
                return
            }
            let balance = try JSONDecoder().decode(CellBalance.self, from: data)
            let summary = balance.items.map { "\($0.product) — \($0.quantity) ед." }.joined(separator: ", ")
            voice.say("Ячейка \(balance.address). " + (balance.error ?? (summary.isEmpty ? "Пусто." : summary)))
        } catch {
            voice.say("Не удалось получить остатки с сервера.")
        }
    }

    private func locateProduct(_ query: String) async {
        guard !query.isEmpty, let url = serverURL("/warehouse") else {
            voice.say("Назови товар для поиска.")
            return
        }
        do {
            let (data, response) = try await send(URLRequest(url: url, timeoutInterval: 5)) {}
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let cells = try JSONDecoder().decode(CellList.self, from: data).cells
            let matches = cells.filter { cell in
                cell.items.contains { $0.product.localizedCaseInsensitiveContains(query) }
            }
            if matches.isEmpty { voice.say("Товар не найден.") }
            else { voice.say("Товар есть в ячейках: " + matches.map(\.address).joined(separator: ", ")) }
        } catch {
            voice.say("Не удалось загрузить список ячеек.")
        }
    }

    private struct CellList: Decodable {
        let cells: [CellBalance]
    }

    private struct CellBalance: Decodable {
        struct Item: Decodable {
            let product: String
            let quantity: Int
        }
        let address: String
        let items: [Item]
        let error: String?
    }

    private func checkConnection() async {
        guard let url = serverURL("/health") else {
            status = "Введи IPv4-адрес Mac или HTTPS-адрес сервера."
            return
        }

        checking = true
        status = "Проверяю…"
        defer { checking = false }

        do {
            let request = URLRequest(url: url, timeoutInterval: 5)
            let (data, response) = try await send(request) {
                status = "Связь прервалась. Повторяю проверку…"
            }
            let health = try JSONDecoder().decode(HealthResponse.self, from: data)
            if (response as? HTTPURLResponse)?.statusCode == 200,
               health.service == "warehouse-test", health.status == "ok" {
                status = "Подключение работает. Сервер склада ответил."
            } else {
                status = "Получен неожиданный ответ сервера."
            }
        } catch {
            status = "Ошибка подключения или ответа: \(error.localizedDescription)"
        }
    }

    private func IPv4AddressIsValid(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy {
            !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } && UInt8($0) != nil
        }
    }

    private func updateTask(confirm: Bool = false, quiet: Bool = false) async {
        guard !updating else { return }
        let path = confirm ? "/task/confirm/\(task?.id ?? 0)" : "/task"
        guard let url = serverURL(path) else {
            taskMessage = "Укажи IP Mac или HTTPS-адрес сервера."
            return
        }

        updating = true
        defer { updating = false }

        do {
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.httpMethod = confirm ? "POST" : "GET"
            if confirm, let scannedCode {
                request.setValue(scannedCode, forHTTPHeaderField: "X-Product-Code")
            }
            if confirm, let scannedCell {
                request.setValue(scannedCell, forHTTPHeaderField: "X-Location-Code")
            }
            let (data, response) = try await send(request) {
                if !quiet { taskMessage = "Связь прервалась. Повторяю запрос задания…" }
            }
            guard let http = response as? HTTPURLResponse else {
                taskMessage = "Сервер вернул ответ без статуса HTTP."
                return
            }
            if http.statusCode == 401 {
                taskMessage = "Введи пароль облачного склада в настройках."
                return
            }
            guard http.statusCode == 200 || http.statusCode == 409 else {
                taskMessage = "Сервер вернул HTTP \(http.statusCode). Проверь адрес и версию сервера."
                return
            }
            let result = try JSONDecoder().decode(Placement.self, from: data)
            if task?.id != result.id || result.state != "pending" {
                scannedOrigin = nil
                scannedCode = nil
                scannedCell = nil
                taskCandidate = ""
            }
            if result.state == "pending", let id = result.id, id != lastAnnouncedTaskID {
                lastAnnouncedTaskID = id
                newTaskNotice = true
                let message = UNMutableNotificationContent()
                message.title = "Новое задание на складе"
                message.body = ([result.title] + [result.source, result.destination].compactMap { $0 }).joined(separator: " · ")
                message.sound = .default
                let notice = UNNotificationRequest(identifier: "warehouse-task-" + String(id),
                                                   content: message, trigger: nil)
                try? await UNUserNotificationCenter.current().add(notice)
            } else if result.state != "pending" {
                newTaskNotice = false
            }
            guard http.statusCode == 200 else {
                task = result
                taskMessage = result.error ?? "Задание сейчас недоступно."
                return
            }
            task = result
            if !quiet { taskMessage = result.state == "absent" ? "Оператор пока не создал задание." : "" }
        } catch let error as URLError {
            if quiet { return }
            if confirm {
                taskMessage = "Ответ на подтверждение потерян. Нажми «Обновить задание», чтобы проверить, выполнено ли оно."
            } else {
                taskMessage = "Связь с \(url.host ?? address): \(error.localizedDescription) (\(error.errorCode))."
            }
        } catch is DecodingError {
            taskMessage = "Сервер ответил, но формат задания не совпадает. Перезапусти health_server.py."
        } catch {
            taskMessage = "Ошибка запроса: \(error.localizedDescription)"
        }
    }

    private struct Placement: Decodable {
        let state: String
        let id: Int?
        let requires_scan: Bool
        var requiresScan: Bool { requires_scan }
        let title: String
        let product: String?
        let source: String?
        let destination: String?
        let quantity: Int?
        let valid_codes: [String]?
        var validCodes: [String]? { valid_codes }
        let error: String?
    }

    private struct HealthResponse: Decodable {
        let service: String
        let status: String
    }
}


private struct ProductScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: () -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        ScannerController(onCode: onCode, onError: onError)
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        private let session = AVCaptureSession()
        private let cameraQueue = DispatchQueue(label: "warehouse.camera")
        private let shade = CAShapeLayer()
        private let frameLayer = CAShapeLayer()
        private var preview: AVCaptureVideoPreviewLayer?
        private var isConfigured = false
        private var didReadCode = false
        private let onCode: (String) -> Void
        private let onError: () -> Void

        init(onCode: @escaping (String) -> Void, onError: @escaping () -> Void) {
            self.onCode = onCode
            self.onError = onError
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input) else { return }
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            guard output.availableMetadataObjectTypes.contains(.qr) else { return }
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr, .ean13].filter { output.availableMetadataObjectTypes.contains($0) }

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            view.layer.addSublayer(layer)
            frameLayer.strokeColor = UIColor.systemYellow.cgColor
            frameLayer.fillColor = UIColor.clear.cgColor
            frameLayer.lineWidth = 4
            shade.fillColor = UIColor.black.withAlphaComponent(0.42).cgColor
            shade.fillRule = .evenOdd
            view.layer.addSublayer(shade)
            view.layer.addSublayer(frameLayer)
            preview = layer
            isConfigured = true
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
            let side = min(view.bounds.width, view.bounds.height) * 0.74
            let rect = CGRect(x: view.bounds.midX-side/2, y: view.bounds.midY-side/2, width: side, height: side)
            let mask = UIBezierPath(rect: view.bounds)
            mask.append(UIBezierPath(rect: rect))
            shade.path = mask.cgPath
            let path = UIBezierPath()
            for x in [rect.minX, rect.maxX] {
                for y in [rect.minY, rect.maxY] {
                    path.move(to: CGPoint(x: x + (x == rect.minX ? 26 : -26), y: y))
                    path.addLine(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x, y: y + (y == rect.minY ? 26 : -26)))
                }
            }
            frameLayer.path = path.cgPath
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard isConfigured else {
                onError()
                return
            }
            cameraQueue.async { [session] in session.startRunning() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            cameraQueue.async { [session] in session.stopRunning() }
            super.viewWillDisappear(animated)
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput,
                            didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !didReadCode,
                  let object = objects.first as? AVMetadataMachineReadableCodeObject,
                  let code = object.stringValue else { return }
            didReadCode = true
            onCode(code)
        }
    }
}


private struct WarehouseActionStyle: ButtonStyle {
    let gold: Color
    let ink: Color
    var expanded = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(expanded ? .title3.bold() : .body.weight(.semibold))
            .foregroundStyle(isEnabled ? ink : Color.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: expanded ? .infinity : nil, minHeight: expanded ? 56 : nil)
            .contentShape(Rectangle())
            .background(isEnabled ? gold : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .opacity(configuration.isPressed ? 0.82 : 1)
    }
}
