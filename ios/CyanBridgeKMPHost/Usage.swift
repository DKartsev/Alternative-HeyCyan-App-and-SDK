import Foundation
#if os(iOS)
import SwiftUI
import CyanBridgeShared
extension Usage: LiteHost {}
#endif

typealias Event = [String: Any]
struct Bill: Codable {
    var dollars = [Double](repeating: 0, count: 4)
    var counts = [Int](repeating: 0, count: 4)
    var total: Double { dollars.reduce(0,+) }
    mutating func add(_ other: Bill) {
        for i in dollars.indices { dollars[i] += other.dollars[i]; counts[i] += other.counts[i] }
    }
}

final class Usage: NSObject {
    static let shared = Usage()
    static let mini = "gpt-realtime-2.1-mini"
    static let rates = [
        mini: [0.6, 2.4, 10, 20, 0.8, 0.06, 0.3, 0.08],
        "gpt-realtime-2.1": [4,24,32,64,5,0.4,0.4,0.5],
        "gpt-4.1-mini": [0.4,1.6,0,0,0.4,0.1,0,0.1],
        "gpt-4.1": [2,8,0,0,2,0.5,0,0.5]
    ]
    private let prefs: UserDefaults
    private let lock = NSLock()
    private var held = [String: (String,Double,Bool)]()
    private var session = Bill()
    private var days = [String: Bill]()
    init(prefs: UserDefaults = .standard) {
        self.prefs = prefs
        super.init()
        prefs.register(defaults: ["budget.day": 0.5, "budget.month": 10.0])
        if let data = prefs.data(forKey: "oa.ledger"), let saved = try? JSONDecoder().decode([String: Bill].self, from: data) {
            days = saved
        }
    }

    func present(command: String) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("OpenAISettings"), object: command)
        }
    }
    func frame(jpeg: Data?) {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Notification.Name("LitePhoto"), object: jpeg) }
    }
    func price(_ model: String, _ i: Int) -> Double {
        let k = "price.\(model).\(i)"
        let value = prefs.double(forKey: k)
        return value > 0 && value.isFinite ? value : Self.rates[model]?[i] ?? 0
    }
    private var today: String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year,.month,.day], from: Date())
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }
    private func snapshot() -> (Bill,Bill,Bill,Double,Double) {
        let key = today
        var month = Bill()
        for (day, cost) in days where day.hasPrefix(key.prefix(7)) { month.add(cost) }
        let day = days[key] ?? Bill()
        let inFlight = held.values.reduce(0.0) { $0 + $1.1 }
        let daily = prefs.double(forKey: "budget.day"), monthly = prefs.double(forKey: "budget.month")
        return (session,day,month,min(daily-day.total,monthly-month.total)-inFlight,
                max(day.total/max(0.000001,daily),month.total/max(0.000001,monthly)))
    }
    func report() -> (Bill,Bill,Bill,Double,Double) {
        lock.lock(); defer { lock.unlock() }
        return snapshot()
    }
    func permitted(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return held[id] != nil && snapshot().3 >= 0
    }
    func resetSession() { lock.lock(); session = Bill(); lock.unlock() }
    func reserve(model: String, size: Int32, image: Bool) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard Self.rates[model] != nil else { return nil }
        let realtime = model.hasPrefix("gpt-realtime")
        let input = Double(max(0,size)) * (realtime ? max(price(model,2),price(model,0)) : price(model,0))
        let output = realtime ? 768 * max(price(model,3),price(model,1)) : 2048 * price(model,1)
        let reserve = (input + output + (image ? 2400 * price(model,4) : 0) + 128 * price(model,0)) / 1e6
        guard snapshot().3 >= reserve else { return nil }
        let id = UUID().uuidString
        held[id] = (model,reserve,image)
        return id
    }
    func release(_ id: String) { lock.lock(); held[id] = nil; lock.unlock() }
    func settle(ticket: String, body: String?) {
        let json = body.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? Event }
        finish(ticket, json?["usage"] as? Event)
    }
    func finish(_ id: String, _ usage: Event?) {
        lock.lock(); defer { lock.unlock() }
        guard let (model,estimate,image) = held.removeValue(forKey: id) else { return }
        var cost = Bill()
        if let u = usage {
            let input = u["input_token_details"] as? Event ?? u["prompt_tokens_details"] as? Event ?? [:]
            let output = u["output_token_details"] as? Event ?? u["completion_tokens_details"] as? Event ?? [:]
            let cached = input["cached_tokens_details"] as? Event ?? [:]
            let n = u["input_tokens"] as? Int ?? u["prompt_tokens"] as? Int ?? 0
            let m = u["output_tokens"] as? Int ?? u["completion_tokens"] as? Int ?? 0
            let a = input["audio_tokens"] as? Int ?? 0
            let b = output["audio_tokens"] as? Int ?? 0
            let c = input["cached_tokens"] as? Int ?? 0
            let v = input["image_tokens"] as? Int ?? (image && u["prompt_tokens"] != nil ? min(max(0,n-c), 1000) : 0)
            let ca = cached["audio_tokens"] as? Int ?? 0
            let cv = cached["image_tokens"] as? Int ?? 0
            let ct = max(0,c-ca-cv)
            let t = max(0,n-a-v-ct)
            cost.counts = [t+m-b,max(0,a-ca)+b,max(0,v-cv),c]
            let units = [t,m-b,a-ca,b,v-cv,ct,ca,cv]
            for (i,group) in [0,0,1,1,2,3,3,3].enumerated() {
                cost.dollars[group] += Double(max(0,units[i])) * price(model,i) / 1e6
            }
        } else {
            cost.dollars[model.hasPrefix("gpt-realtime") ? 1 : 0] = estimate
        }
        let previous = snapshot().4
        session.add(cost)
        days[today,default: Bill()].add(cost)
        prefs.set(try? JSONEncoder().encode(days), forKey: "oa.ledger")
        let ratio = snapshot().4
        if let threshold = [100,95,80].first(where: { previous < Double($0)/100 && ratio >= Double($0)/100 }) {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Notification.Name("LiteBudget"), object: threshold)
            }
        }
    }
}

#if os(iOS)
struct Costs: View {
    @AppStorage("budget.day") var day = 0.5
    @AppStorage("budget.month") var month = 10.0
    @State var model = Usage.mini
    @State var refresh = 0
    var body: some View {
        Form {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let r = Usage.shared.report()
                VStack(alignment: .leading, spacing: 10) {
                    if r.4 >= 0.8 { Text(r.4 >= 0.95 ? "Израсходовано ≥95%" : "Израсходовано ≥80%").foregroundStyle(.orange) }
                    line("Сеанс", r.0)
                    line("Сегодня", r.1)
                    line("Месяц", r.2)
                }
            }
            Section("Лимиты, USD") {
                field("День", $day)
                field("Месяц", $month)
                Text("Локальная оценка не гарантирует совпадения со счётом OpenAI. При отсутствии usage учитывается резерв. В Chat Completions доля фото в общем вводе приблизительная.").font(.footnote)
            }
            Section("USD за миллион токенов") {
                Picker("Модель", selection: $model) {
                    ForEach(Usage.rates.keys.sorted(), id: \.self) { Text($0) }
                }
                ForEach(0..<8, id: \.self) { i in
                    if Usage.rates[model]![i] > 0 {
                        field(["Текст вход","Текст выход","Аудио вход","Аудио выход","Фото","Кеш текста","Кеш аудио","Кеш фото"][i],
                              Binding(get: { Usage.shared.price(model,i) }, set: {
                            UserDefaults.standard.set($0, forKey: "price.\(model).\(i)")
                            refresh += 1
                        }))
                    }
                }
            }
        }.navigationTitle("Расходы API")
    }
    func field(_ label: String, _ binding: Binding<Double>) -> some View {
        HStack { Text(label); TextField(label, value: binding, format: .number).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
    }
    func line(_ title: String, _ b: Bill) -> some View {
        VStack(alignment: .leading) {
            Text(String(format: "%@  $%.5f",title,b.total)).bold()
            ForEach(0..<4, id: \.self) { i in
                Text(String(format: "%@   %d  ·  $%.5f",["Текст","Аудио","Фото","Кеш"][i],b.counts[i],b.dollars[i])).font(.caption)
            }
        }
    }
}
#endif
