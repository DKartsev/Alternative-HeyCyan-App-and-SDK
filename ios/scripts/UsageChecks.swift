import Foundation

@main
struct UsageChecks {
    static func main() {
        let suite = "lite-check-" + UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let ledger = Usage(prefs:prefs)
        precondition(ledger.report().3 == 0.5)
        let id = ledger.reserve(model:Usage.mini,size:4500,image:true)!
        precondition(ledger.report().3 < 0.5)
        let cached: Event = ["text_tokens":10,"audio_tokens":20,"image_tokens":30]
        let input: Event = ["text_tokens":100,"audio_tokens":200,"image_tokens":300,
                            "cached_tokens":60,"cached_tokens_details":cached]
        ledger.finish(id,["input_tokens":600,"input_token_details":input,
                          "output_tokens":30,"output_token_details":["audio_tokens":20]])
        let bill = ledger.report().0
        precondition(bill.counts == [100,200,270,60])
        // 54 + 24 + 1800 + 400 + 216 + 0.6 + 6 + 2.4
        precondition(abs(bill.total - 0.002503) < 1e-10)
        ledger.finish(id,nil)
        let restored = Usage(prefs:prefs)
        precondition(restored.report().1.total == bill.total && restored.report().2.total == bill.total)
        prefs.set(0.003,forKey:"budget.day")
        precondition(restored.reserve(model:Usage.mini,size:1,image:false) == nil)
        prefs.set(1,forKey:"budget.day")
        prefs.set(0.001,forKey:"budget.month")
        precondition(restored.reserve(model:"gpt-4.1",size:500,image:false) == nil)
        print("Usage checks passed")
    }
}
