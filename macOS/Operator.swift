import CoreImage
import SwiftUI

@main
struct WarehouseOperator: App {
    init() {
        if let url = Bundle.main.url(forResource: "WarehouseIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            NSApplication.shared.applicationIconImage = image
        }
    }

    var body: some Scene {
        WindowGroup("Оператор склада") {
            OperatorView()
                .frame(minWidth: 820, minHeight: 600)
        }
        .defaultSize(width: 1050, height: 760)
    }
}

private struct Placement: Decodable {
    let product_id: String?
    let label_address: String?
    let state: String
    let title: String
    let source: String?
    let destination: String?
    let quantity: Int?
    let error: String?
}

private struct Warehouse: Decodable {
    struct Product: Decodable, Identifiable {
        let id: String
        let name: String
        let sku: String
        let barcode: String
    }

    struct Cell: Decodable, Identifiable {
        struct Item: Decodable {
            let product_id: String?
            let product: String
            let sku: String
            let quantity: Int
        }
        var id: String { address }
        let address: String
        let zone: String
        let capacity: Int?
        var fill: Double { Double(total) / Double(max(capacity ?? 0, 1)) }
        let items: [Item]
        var total: Int { items.reduce(0) { $0 + $1.quantity } }
    }

    struct Entry: Decodable {
        let id: Int?
        let kind: String?
        let time: String
        let operation: String
        let source: String?
        let destination: String?
        let quantity: Int
    }

    let cells: [Cell]
    let journal: [Entry]
    let products: [Product]?
}

private enum Operation: String, CaseIterable {
    case place, move, pick
    var title: String {
        switch self {
        case .place: "Размещение"
        case .move: "Перемещение"
        case .pick: "Отбор"
        }
    }
}

@MainActor
private final class OperatorModel: ObservableObject {
    @Published var placement: Placement?
    @Published var warehouse: Warehouse?
    @Published var operation = Operation.place
    @Published var productID = "P0001"
    @Published var source = "A-1-1"
    @Published var destination = "A-1-2"
    @Published var quantity = "1"
    @Published var query = ""
    @Published var selectedCell: String?
    @Published var labelAddress: String?
    @Published var connected = false
    @Published var creating = false
    @Published var message = ""
    @Published var completionNotice: String?
    @Published var completionNoticeID: Int?
    @Published var tab: OperatorTab = .map
    var lastCompletionID: Int?
}

private enum OperatorTab: Hashable { case map, journal, labels }

private final class OperatorConnectionSettings: ObservableObject {
    @Published var open = false
    @Published var password = ""
}

private struct OperatorView: View {
    @AppStorage("operatorServerURL") private var serverAddress = ""
    @StateObject private var connectionSettings = OperatorConnectionSettings()
    private var server: URL? {
        let input = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.isEmpty { return URL(string: "http://127.0.0.1:8765/") }
        guard let url = URL(string: input), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        return url
    }
    @StateObject private var model = OperatorModel()
    @Environment(\.colorScheme) private var colorScheme
    private let graphite = Color(red: 0.13, green: 0.12, blue: 0.10)
    private let gold = Color(red: 1.0, green: 0.85, blue: 0.44)
    private var accent: Color {
        colorScheme == .dark ? gold : Color(red: 0.44, green: 0.29, blue: 0.03)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Label { Text("Склад") } icon: { Image(nsImage: NSApp.applicationIconImage).resizable().scaledToFit().frame(width: 52, height: 52) }
                        .symbolRenderingMode(.hierarchical)
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                    Text("Рабочее место оператора").foregroundStyle(.white.opacity(0.85))
                }
                Spacer()
                Button { connectionSettings.open = true } label: {
                    Label("Подключение", systemImage: "gearshape")
                }
                Label(model.connected ? "Сервер подключён" : "Нет связи с сервером",
                      systemImage: model.connected ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(model.connected ? gold : Color.white.opacity(0.85))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.white.opacity(0.10), in: Capsule())
            }

            .foregroundStyle(.white)
            .padding(20)
            .background(graphite, in: RoundedRectangle(cornerRadius: 16))

            if let notice = model.completionNotice {
                HStack {
                    Label(notice, systemImage: "bell.badge.fill")
                    Spacer()
                    Button("Закрыть") { model.completionNotice = nil }
                }
                .padding(12)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityAddTraits(.updatesFrequently)
                .task(id: model.completionNoticeID) {
                    let id = model.completionNoticeID
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    if model.completionNoticeID == id { model.completionNotice = nil }
                }
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    if let placement = model.placement, placement.state == "pending" {
                        Text(placement.title.isEmpty ? "Задание ещё не создано" : placement.title)
                            .font(.headline)
                        Text("Ожидает кладовщика")
                        if let quantity = placement.quantity {
                            Text([placement.source, placement.destination].compactMap { $0 }.joined(separator: " → ") + " · \(quantity) ед.")
                                .monospacedDigit()
                        }
                    }
                    Picker("Операция", selection: $model.operation) {
                        ForEach(Operation.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .tint(nil)
                    Picker("Товар", selection: $model.productID) {
                        ForEach(model.warehouse?.products ?? []) { product in
                            Text(product.name + " · " + product.sku).tag(product.id)
                        }
                    }
                    HStack {
                        if model.operation != .place {
                            addressPicker("Откуда", selection: $model.source)
                        }
                        if model.operation != .pick {
                            addressPicker("Куда", selection: $model.destination)
                        }
                        TextField("Количество", text: $model.quantity)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 105)
                        Button("Создать задание") { Task { await create() } }
                            .buttonStyle(OperatorActionStyle(gold: gold, ink: graphite))
                            .disabled(creationBlocker != nil)
                    }
                    if let reason = creationBlocker {
                        Label(reason, systemImage: "info.circle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if model.operation == .place, let cell = recommendedCell {
                        Button("Рекомендуемая ячейка: " + cell.address) { model.destination = cell.address }
                            .help("Сначала ищем ячейку с этим товаром, затем пустую ячейку со свободным местом.")
                    }
                    if model.operation != .place {
                        Text((quantity ?? 0) > availableQuantity
                             ? "Недостаточно товара в \(model.source). Доступно: \(availableQuantity) ед."
                             : "В выбранной ячейке: \(availableQuantity) ед.")
                            .foregroundStyle((quantity ?? 0) > availableQuantity ? accent : Color.secondary)
                    }
                    if !model.message.isEmpty { Text(model.message).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            TabView(selection: $model.tab) {
                mapTab.tabItem { Label("Карта", systemImage: "square.grid.3x3") }.tag(OperatorTab.map)
                journalTab.tabItem { Label("Журнал", systemImage: "list.bullet.rectangle") }.tag(OperatorTab.journal)
                qrTab.tabItem { Label("Этикетки", systemImage: "qrcode") }.tag(OperatorTab.labels)
            }
        }
        .padding(22)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(accent)
        .sheet(isPresented: $connectionSettings.open) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Подключение к складу").font(.headline)
                TextField("HTTPS-адрес. Пусто — локальный сервер", text: $serverAddress)
                    .textFieldStyle(.roundedBorder)
                SecureField("Пароль облачного склада", text: $connectionSettings.password)
                    .textFieldStyle(.roundedBorder)
                Button("Готово") { connectionSettings.open = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            .frame(width: 440)
        }
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private var quantity: Int? {
        guard let value = Int(model.quantity), (1...1_000_000).contains(value) else { return nil }
        return value
    }

    private var recommendedCell: Warehouse.Cell? {
        guard let quantity else { return nil }
        let eligible = (model.warehouse?.cells ?? []).filter {
            ($0.capacity ?? 0) >= $0.total + quantity
        }
        return eligible.first { $0.items.contains { $0.product_id == model.productID } }
            ?? eligible.first { $0.total == 0 }
            ?? eligible.max { ($0.capacity ?? 0) - $0.total < ($1.capacity ?? 0) - $1.total }
    }

    private func cellColor(_ cell: Warehouse.Cell) -> Color {
        guard cell.total > 0 else { return .gray.opacity(0.14) }
        if cell.fill >= 0.8 { return .red.opacity(0.34) }
        if cell.fill >= 0.5 { return .orange.opacity(0.34) }
        return accent.opacity(0.20)
    }

    private var availableQuantity: Int {
        model.warehouse?.cells.first { $0.address == model.source }?.items
            .first { $0.product_id == model.productID }?.quantity ?? 0
    }

    private func addressPicker(_ label: String, selection: Binding<String>) -> some View {
        Picker(label, selection: selection) {
            ForEach(model.warehouse?.cells ?? []) { cell in
                Text(cell.address).tag(cell.address)
            }
        }
    }

    private struct NewTask: Encodable {
        let operation: String
        let product_id: String
        let source: String
        let destination: String
        let quantity: Int
    }

    private var mapTab: some View {
        let cells = model.warehouse?.cells ?? []
        let term = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = cells.filter { cell in
            term.isEmpty || cell.items.contains {
                $0.product.localizedCaseInsensitiveContains(term) || $0.sku.localizedCaseInsensitiveContains(term)
            }
        }
        return VStack(alignment: .leading) {
            TextField("Поиск по названию или SKU", text: $model.query)
                .textFieldStyle(.roundedBorder)
            Text("Серый — пусто · Жёлтый — до 50% · Оранжевый — от 50% · Красный — от 80%")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Set(filtered.map(\.zone)).sorted(), id: \.self) { zone in
                        Text("Зона \(zone)").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88))]) {
                            ForEach(filtered.filter { $0.zone == zone }) { cell in
                                Button {
                                    model.selectedCell = cell.address
                                } label: {
                                    VStack(spacing: 4) {
                                        Text(cell.address).font(.caption.bold())
                                        Text("\(cell.total) ед.").monospacedDigit()
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 48)
                                    .background(cellColor(cell),
                                                in: RoundedRectangle(cornerRadius: 7))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 7)
                                            .strokeBorder(model.selectedCell == cell.address ? accent : .clear, lineWidth: 2)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    if filtered.isEmpty && model.warehouse != nil { Text("Ячейки с таким товаром не найдены.") }
                }
            }
            if let cell = cells.first(where: { $0.address == model.selectedCell }) {
                Divider()
                Text(cell.address).font(.headline)
                if let capacity = cell.capacity { Text("Загрузка: \(cell.total) / \(capacity) ед.").foregroundStyle(.secondary) }
                if cell.items.isEmpty { Text("Ячейка пуста.") }
                ForEach(Array(cell.items.enumerated()), id: \.offset) { _, item in
                    Text("\(item.product) · \(item.sku) · \(item.quantity) ед.")
                }
            }
        }
        .padding()
    }

    private var journalTab: some View {
        let entries = model.warehouse?.journal ?? []
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if entries.isEmpty { Text("Записей пока нет.") }
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading) {
                        Text(entry.operation).font(.headline)
                        Text("\(entry.time) · \(entry.source ?? "—") → \(entry.destination ?? "—") · \(entry.quantity) ед.")
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }

    private var qrTab: some View {
        let activeTask = model.placement.flatMap { $0.state == "pending" ? $0 : nil }
        let address = activeTask?.label_address ?? model.labelAddress ?? model.destination
        let cell = model.warehouse?.cells.first { $0.address == address }
        return ScrollView {
            HStack(alignment: .top, spacing: 16) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("QR ячейки", systemImage: "square.grid.3x3").font(.headline)
                        addressPicker("Адрес", selection: Binding(
                            get: { activeTask?.label_address ?? model.labelAddress ?? model.destination },
                            set: { model.labelAddress = $0 }
                        ))
                        .disabled(activeTask?.label_address != nil)
                        if let image = barcodeImage(address) {
                            Image(nsImage: image).resizable().interpolation(.none).scaledToFit()
                                .frame(width: 180, height: 180)
                                .accessibilityLabel("QR ячейки " + address)
                        }
                        HStack {
                            Text(address).font(.system(.title3, design: .monospaced).bold())
                                .textSelection(.enabled)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(address, forType: .string)
                            } label: { Label("Скопировать адрес", systemImage: "doc.on.doc") }
                        }
                        if let cell {
                            Text("Загрузка: \(cell.total) / \(cell.capacity ?? 0) ед.")
                                .foregroundStyle(.secondary)
                            if cell.items.isEmpty { Text("Ячейка пуста.").foregroundStyle(.secondary) }
                            ForEach(Array(cell.items.enumerated()), id: \.offset) { _, item in
                                Text("\(item.product) · \(item.quantity) ед.")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("QR товара", systemImage: "shippingbox").font(.headline)
                        Picker("Товар", selection: Binding(
                            get: { activeTask?.product_id ?? model.productID },
                            set: { model.productID = $0 }
                        )) {
                            ForEach(model.warehouse?.products ?? []) { product in
                                Text(product.name).tag(product.id)
                            }
                        }
                        .disabled(activeTask?.product_id != nil)
                        if let product = model.warehouse?.products?.first(where: { $0.id == (activeTask?.product_id ?? model.productID) }) {
                            if let image = barcodeImage(product.barcode) {
                                Image(nsImage: image).resizable().interpolation(.none).scaledToFit()
                                    .frame(width: 180, height: 180)
                                    .accessibilityLabel("QR товара " + product.name)
                            }
                            Text(product.sku).font(.title3.bold()).textSelection(.enabled)
                            Text(product.barcode).monospacedDigit().textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
        }
    }

    private func barcodeImage(_ value: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(value.utf8), forKey: "inputMessage")
        guard let code = filter.outputImage?.transformed(by: .init(scaleX: 6, y: 6)) else { return nil }
        let bounds = code.extent.insetBy(dx: -24, dy: -24)
        let white = CIImage(color: .white).cropped(to: bounds)
        guard let image = CIContext().createCGImage(code.composited(over: white), from: bounds) else { return nil }
        return NSImage(cgImage: image, size: bounds.size)
    }

    private var creationBlocker: String? {
        if !model.connected || model.warehouse?.products == nil { return "Проверь подключение к серверу." }
        if model.creating { return "Задание отправляется…" }
        if model.placement?.state == "pending" { return "На iPhone ещё открыто предыдущее задание. Сначала заверши его." }
        guard let quantity else { return "Введи целое положительное количество." }
        if model.operation != .place && quantity > availableQuantity {
            return "Выбери ячейку с этим товаром или уменьши количество. Доступно: " + String(availableQuantity)
        }
        if model.operation == .move && model.source == model.destination { return "Выбери другую ячейку назначения." }
        return nil
    }

    private func refresh() async {
        do {
            async let task: Placement = get("task")
            async let snapshot: Warehouse = get("warehouse")
            (model.placement, model.warehouse) = try await (task, snapshot)
            model.connected = true
            let entry = model.warehouse?.journal.first { $0.id != nil }
            let completionID = entry?.id ?? 0
            if let previous = model.lastCompletionID, completionID > previous, let entry {
                let route = [entry.source, entry.destination].compactMap { $0 }.joined(separator: " → ")
                model.completionNoticeID = completionID
                model.completionNotice = "Выполнено: \(entry.operation) · \(route) · \(entry.quantity) ед."
            }
            model.lastCompletionID = completionID
        } catch {
            model.connected = false
        }
    }

    private func makeRequest(_ path: String, timeout: TimeInterval) throws -> URLRequest {
        guard let server else { throw URLError(.badURL) }
        var request = URLRequest(url: server.appending(path: path), timeoutInterval: timeout)
        let password = connectionSettings.password
        if server.scheme == "https", !password.isEmpty {
            let encoded = Data(("warehouse:" + password).utf8).base64EncodedString()
            request.setValue("Basic " + encoded, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        let request = try makeRequest(path, timeout: 15)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func create() async {
        guard !model.creating, let quantity else { return }
        model.creating = true
        model.message = ""
        defer { model.creating = false }
        do {
            var request = try makeRequest("task/create", timeout: 15)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(NewTask(
                operation: model.operation.rawValue, product_id: model.productID,
                source: model.source, destination: model.destination, quantity: quantity
            ))
            let (data, response) = try await URLSession.shared.data(for: request)
            let result = try JSONDecoder().decode(Placement.self, from: data)
            model.placement = result
            if (response as? HTTPURLResponse)?.statusCode != 200 {
                model.message = result.error ?? "Задание не создано."
            }
        } catch {
            model.message = "Ответ не получен. Проверь статус задания перед повтором."
        }
        await refresh()
    }
}


private struct OperatorActionStyle: ButtonStyle {
    let gold: Color
    let ink: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isEnabled ? ink : Color.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isEnabled ? gold : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            .opacity(configuration.isPressed ? 0.82 : 1)
    }
}
