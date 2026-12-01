import Foundation

typealias J = [String: Any]

/// Persists user / worlds / models as JSON in the app's Documents folder
/// (visible in the Files app: On My iPhone > Blockspatch).
final class Store {
    static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static let dataDir = docs.appendingPathComponent("data")
    static let s3Dir = docs.appendingPathComponent("s3")

    static let big = 999_999_999
    static let setId = 123789456   // the one owned building set that carries the template worlds

    var user: J
    var worlds: J
    var models: J
    var catalog: [J] = []     // block_items_json.txt copied from the game (Resources/)

    init() {
        try? FileManager.default.createDirectory(at: Store.dataDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Store.s3Dir, withIntermediateDirectories: true)
        let defaultUser: J = [
            "id": 1, "username": "Player", "auth_token": "local-token",
            "coins": 100000, "gems": 1000, "birth_date": "2000-01-01",
            "agreed_to_tos": true, "agreed_to_u2u_tos": true, "is_premium": true,
            "created_at": "2015-01-01T00:00:00Z"
        ]
        user = (Store.load("user") as? J) ?? defaultUser
        worlds = (Store.load("worlds") as? J) ?? J()
        models = (Store.load("models") as? J) ?? J()
        catalog = Store.loadCatalog()
        topUp()
    }

    /// "Unlimited" mode: the server is authoritative, so every response carries maxed-out balances.
    func topUp() {
        for k in ["coins", "gems", "game_coins", "game_gems", "user_coins", "user_gems"] {
            user[k] = Store.big
        }
        user["is_premium"] = true
        user["subscription_tier"] = 3
        // Owned building sets decide which template worlds the game shows (see Server.starterSet()).
        user["purchased_building_set_ids"] = [Store.setId]
        user["store_building_set_ids"] = [Any]()
        user["random_gift_model_ids"] = [Any]()
        user["completed_puzzles_ids"] = [Any]()
    }

    static func loadCatalog() -> [J] {
        guard let path = Bundle.main.path(forResource: "block_items_json", ofType: "txt"),
              let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [J] else { return [] }
        return arr
    }

    static func load(_ name: String) -> Any? {
        guard let d = try? Data(contentsOf: dataDir.appendingPathComponent(name + ".json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }

    func save(_ name: String, _ obj: Any) {
        guard JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) else { return }
        try? d.write(to: Store.dataDir.appendingPathComponent(name + ".json"))
    }
}

enum Log {
    static var sink: ((String) -> Void)?
    static let url = Store.docs.appendingPathComponent("server.log")
    private static let lock = NSLock()

    static func write(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let line = "\(f.string(from: Date())) \(s)\n"
        lock.lock()
        if let d = line.data(using: .utf8) {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(d)
                h.closeFile()
            } else {
                try? d.write(to: url)
            }
        }
        lock.unlock()
        DispatchQueue.main.async { sink?(line) }
    }
}
