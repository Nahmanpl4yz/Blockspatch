import Foundation
import Network

struct Req {
    var method: String
    var target: String
    var path: String
    var body: Data
    var headers: [String: String] = [:]

    /// Returns nil until the whole request (headers + Content-Length body) has arrived.
    static func parse(_ buf: Data) -> Req? {
        guard let r = buf.range(of: Data([13, 10, 13, 10])) else { return nil }
        guard let head = String(data: buf.subdata(in: 0..<r.lowerBound), encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers = [String: String]()
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") {
                let key = l[..<i].lowercased()
                let val = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }
        let len = Int(headers["content-length"] ?? "0") ?? 0
        let start = r.upperBound
        if buf.count - start < len { return nil }
        let body = buf.subdata(in: start..<(start + len))
        let target = String(parts[1])
        let path = target.components(separatedBy: "?")[0]
        return Req(method: String(parts[0]), target: target, path: path, body: body, headers: headers)
    }
}

struct Resp {
    var code: Int
    var body: Data
    var ctype: String
}

/// Full-match regex helper. Returns capture groups (index 0 = whole match) or nil.
func rx(_ pattern: String, _ s: String) -> [String]? {
    guard let re = try? NSRegularExpression(pattern: "^" + pattern + "$") else { return nil }
    let ns = s as NSString
    guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
    var out = [String]()
    for i in 0..<m.numberOfRanges {
        let r = m.range(at: i)
        out.append(r.location == NSNotFound ? "" : ns.substring(with: r))
    }
    return out
}

/// The game sends world/model saves as multipart/form-data (not JSON). Returns the text fields.
func parseMultipart(_ r: Req) -> J {
    let ct = r.headers["content-type"] ?? ""
    guard ct.lowercased().hasPrefix("multipart/form-data"),
          let b = ct.components(separatedBy: "boundary=").last else { return J() }
    let boundary = Data(("--" + b.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))).utf8)
    let body = r.body
    var marks = [Range<Data.Index>]()
    var pos = body.startIndex
    while let m = body.range(of: boundary, in: pos..<body.endIndex) {
        marks.append(m)
        pos = m.upperBound
    }
    var out = J()
    if marks.count < 2 { return out }
    for i in 0..<(marks.count - 1) {
        let part = body.subdata(in: marks[i].upperBound..<marks[i + 1].lowerBound)
        guard let sep = part.range(of: Data([13, 10, 13, 10])) else { continue }
        let head = String(data: part.subdata(in: 0..<sep.lowerBound), encoding: .utf8) ?? ""
        var val = part.subdata(in: sep.upperBound..<part.count)
        if val.count >= 2 && val[val.count - 2] == 13 && val[val.count - 1] == 10 { val = val.subdata(in: 0..<(val.count - 2)) }
        let bits = head.components(separatedBy: "; name=\"")
        guard bits.count > 1 else { continue }
        let name = bits[1].components(separatedBy: "\"")[0]
        if head.contains("filename=") { Log.write("    (file part \(name), \(val.count) bytes, not stored)"); continue }
        guard let text = String(data: val, encoding: .utf8) else { continue }
        if text == "true" { out[name] = true }
        else if text == "false" { out[name] = false }
        else { out[name] = text }
    }
    return out
}

/// Turns saved form fields into the world record the client reads back.
func worldRecord(from f: J) -> J {
    var w = f
    if let src = f["source_json_str"] as? String { w["world_source"] = src }   // same key the template worlds use
    w["updated_at"] = ISO8601DateFormatter().string(from: Date())
    return w
}

final class BWServer {
    let port: UInt16
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "blockspatch.server")
    private let store = Store()

    /// Collections the client reads as {"key": [...]}. A bare [] makes it call
    /// -objectForKeyedSubscript: on an NSArray and crash, so every list route returns a dictionary.
    /// Keys were taken from the strings the Blocksworld 1.47.0 binary reads after each request.
    private let wrappedRoutes: [(String, J)] = [
        (#"/api/v1/building_set_franchises"#, ["building_set_franchises": [Any]()]),
        (#"/api/v1/subscription_building_sets"#, ["building_sets": [Any](), "building_set_ids": [Any](), "last_update_timestamp": 1]),
        (#"/api/v1/content-categories"#, ["model_categories": [Any](), "world_categories": [Any]()]),
        (#"/api/v1/current_user/news_feed"#, ["news_feed": [Any]()]),
        (#"/api/v1/current_user/pending_payouts"#, ["pending_payouts": [Any]()]),
        (#"/api/v1/current_user/purchased_u2u_models"#, ["u2u_models": [Any](), "last_update_timestamp": 1]),
        (#"/api/v1/user/\d+/achievements_progress"#, ["achievements_progress": [Any]()]),
        (#"/api/v1/user/\d+/recent_activity"#, ["followers_count": 0, "user_activity": [Any]()]),
        (#"/api/v1/user/\d+/(followers|followed_users)"#, ["users": [Any](), "followers": [Any](), "followed_users": [Any]()]),
        (#"/api/v1/u2u_models(\?.*)?"#, ["u2u_models": [Any]()]),
        (#"/api/v1/users/[^/]+/(liked_worlds)"#, ["worlds": [Any]()]),
        (#"/api/v1/users/[^/]+/(u2u_models)"#, ["u2u_models": [Any]()])
    ]

    // MARK: data shipped in the app bundle (Resources/), taken from the zenith391/bwapi community server

    private func confJSON(_ name: String) -> Any? {
        guard let root = Bundle.main.resourcePath,
              let d = try? Data(contentsOf: URL(fileURLWithPath: root + "/conf/" + name + ".json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }

    /// Template worlds: Resources/world_templates/<name>/{metadata.json, source.json}.
    /// world_source must be a JSON *string*. Two templates share an id in the source data, so ids are made unique.
    private lazy var templates: [J] = self.loadTemplates()

    private func loadTemplates() -> [J] {
        guard let root = Bundle.main.resourcePath else { return [] }
        let dir = root + "/world_templates"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
        var out = [J]()
        var seen = Set<Int>()
        for n in names {
            let base = dir + "/" + n + "/"
            guard let md = try? Data(contentsOf: URL(fileURLWithPath: base + "metadata.json")),
                  var meta = (try? JSONSerialization.jsonObject(with: md)) as? J,
                  let src = try? String(contentsOfFile: base + "source.json", encoding: .utf8) else { continue }
            if var id = meta["id"] as? Int {
                while seen.contains(id) { id += 100000 }
                seen.insert(id)
                meta["id"] = id
            }
            meta["world_source"] = src
            out.append(meta)
        }
        return out
    }

    /// Every block in the catalog, owned: "id:;1|id:;1|..." (the format the reference server uses).
    private lazy var inventoryStr: String = {
        let ids = self.store.catalog.compactMap { $0["id"] as? Int }
        return ids.map { "\($0):;1" }.joined(separator: "|")
    }()

    /// The user object as the iOS client expects it from /current_user: attributes plus templates and block inventory.
    private func userJSON() -> J {
        var u = store.user
        u["world_templates"] = templates
        u["blocks_inventory_str"] = inventoryStr
        return u
    }

    private func starterSet() -> J {
        let set: J = ["id": Store.setId, "title": "Template Worlds", "subtitle": "Community-preserved worlds",
                      "puzzle_subtitle": "", "internal_identifier": "template_worlds",
                      "puzzles": [Any](), "world_templates": templates]
        return set
    }

    /// Single objects are returned both bare and under a key, because the client reads some of them as resp["world"].
    private func withKey(_ key: String, _ o: J) -> J {
        var d = o
        d[key] = o
        return d
    }

    init(port: UInt16) { self.port = port }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        let l = try NWListener(using: params, on: p)
        l.stateUpdateHandler = { state in Log.write("listener: \(state)") }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        listener = l
    }

    // MARK: connection handling

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, err in
            guard let self = self else { c.cancel(); return }
            var buf = acc
            if let d = data { buf.append(d) }
            if let req = Req.parse(buf) {
                let resp = self.handle(req)
                c.send(content: self.wire(resp), completion: .contentProcessed { _ in c.cancel() })
            } else if done || err != nil || buf.count > 64 * 1024 * 1024 {
                c.cancel()
            } else {
                self.read(c, buf)
            }
        }
    }

    private func wire(_ r: Resp) -> Data {
        let reason: String
        switch r.code {
        case 200: reason = "OK"
        case 404: reason = "Not Found"
        case 403: reason = "Forbidden"
        default: reason = "Error"
        }
        let head = "HTTP/1.1 \(r.code) \(reason)\r\nContent-Type: \(r.ctype)\r\nContent-Length: \(r.body.count)\r\nConnection: close\r\n\r\n"
        var d = Data(head.utf8)
        d.append(r.body)
        return d
    }

    private func json(_ code: Int, _ obj: Any) -> Resp {
        var d = Data("{}".utf8)
        if JSONSerialization.isValidJSONObject(obj),
           let x = try? JSONSerialization.data(withJSONObject: obj) {
            d = x
        }
        return Resp(code: code, body: d, ctype: "application/json")
    }

    private func handle(_ r: Req) -> Resp {
        var tag = "OK"
        let resp: Resp
        if r.path.hasPrefix("/api/") {
            let (code, obj) = api(r)
            if let s = obj as? String, s == "UNHANDLED" {
                tag = "UNHANDLED"
                resp = json(200, J())
            } else {
                resp = json(code, obj)
            }
        } else {
            resp = s3(r)
        }
        Log.write("\(tag) \(r.method) \(r.target)")
        if !r.body.isEmpty && r.path.hasPrefix("/api/") {
            let txt = String(data: r.body.prefix(2000), encoding: .utf8) ?? "<binary>"
            Log.write("    body: \(txt)")
        }
        return resp
    }

    // MARK: /api/v1 routes (response shapes are best guesses; fix from the log)

    private func api(_ r: Req) -> (Int, Any) {
        let m = r.method
        let p = r.path
        let j = ((try? JSONSerialization.jsonObject(with: r.body)) as? J) ?? J()
        store.topUp()

        // Unlimited mode: every block is free, every purchase succeeds.
        if p == "/api/v1/block_items/pricing" {
            let items: [J] = store.catalog.compactMap { (item: J) -> J? in
                guard let id = item["id"] else { return nil }
                let e: J = ["block_item_id": id, "gold_pennies": 0, "is_coins_value_flat_rate": false,
                            "a_la_carte_stack_price": 0, "a_la_carte_stack_size": 1]
                return e
            }
            // The client skips loading the prices if the key "not_modified" exists at all (even as false),
            // so it must be omitted. A bare list here crashes it.
            let d: J = ["last_update_timestamp": 1, "block_items_pricing": items]
            return (200, d)
        }
        let purchasePatterns: [String] = [
                #"/api/v1/block_items/a_la_carte_purchases"#,
            #"/api/v1/u2u_models/(blueprints/)?purchases"#,
            #"/api/v1/store/[a-z_]+"#,
            #"/api/v1/spinner/(spin|shuffle|unlock)"#,
            #"/api/v1/worlds/\d+/pay_to_play"#,
            #"/api/v1/current_user/(pay_model_cooldown|pay_world_cooldown|memberships|memberships_free_trial)"#
        ]
        if m == "POST" && purchasePatterns.contains(where: { rx($0, p) != nil }) {
            let ok: J = ["success": true, "coins": Store.big, "gems": Store.big, "user": store.user]
            return (200, ok)
        }

        if p == "/api/v1/app-remote-configuration" {
            if let c = confJSON("app_remote_configuration") as? J { return (200, c) }
            let c: J = ["features": J(), "maintenance": false]
            return (200, c)
        }
        if p == "/api/v1/content-categories", let c = confJSON("content_categories") as? J { return (200, c) }
        if p == "/api/v1/users" && m == "POST" { return (200, userJSON()) }
        // Daily reward removed: always answer "nothing to claim". Must sit before the generic
        // current_user/* handler below, otherwise that one swallows the POST and merges its body.
        if p == "/api/v1/current_user/daily_reward" {
            let d: J = ["claimed": true, "coins": 0, "gems": 0]
            return (200, d)
        }
        if p == "/api/v1/current_user" {
            if ["PUT", "PATCH", "POST"].contains(m) {
                store.user.merge(j) { _, new in new }
                store.save("user", store.user)
            }
            return (200, userJSON())
        }
        if p.hasPrefix("/api/v1/current_user/") && ["PUT", "POST", "PATCH"].contains(m) {
            store.user.merge(j) { _, new in new }
            store.save("user", store.user)
            return (200, userJSON())
        }
        if p == "/api/v1/users/associate-game-center-account" { return (200, userJSON()) }
        if rx(#"/api/v1/users/[^/]+/basic_info"#, p) != nil {
            let u: J = ["id": store.user["id"] ?? 1, "username": store.user["username"] ?? "Player"]
            return (200, u)
        }
        if p == "/api/v1/current_user/community-moderator-status" {
            let d: J = ["is_moderator": false]
            return (200, d)
        }

        // worlds
        if p == "/api/v1/worlds" && m == "POST" {
            let id = (store.worlds.keys.compactMap { Int($0) }.max() ?? 0) + 1
            var w = worldRecord(from: j.isEmpty ? parseMultipart(r) : j)
            w["id"] = id
            w["author_id"] = store.user["id"] ?? 1
            if w["created_at"] == nil { w["created_at"] = w["updated_at"] }
            store.worlds[String(id)] = w
            store.save("worlds", store.worlds)
            return (200, withKey("world", w))
        }
        if p == "/api/v1/current_user/worlds" || rx(#"/api/v1/users/[^/]+/worlds"#, p) != nil {
            let list = store.worlds.values.compactMap { $0 as? J }.sorted { ($0["id"] as? Int ?? 0) > ($1["id"] as? Int ?? 0) }
            let d: J = ["worlds": list, "last_update_timestamp": 1]
            return (200, d)
        }
        if let g = rx(#"/api/v1/worlds/(\d+)(/[a-z_]+)?"#, p) {
            let wid = g[1]
            let sub = g[2]
            if sub.isEmpty {
                switch m {
                case "GET":
                    if let w = store.worlds[wid] as? J { return (200, withKey("world", w)) }
                    let e: J = ["error": "not found"]
                    return (404, e)
                case "PUT", "PATCH":
                    var w = (store.worlds[wid] as? J) ?? ["id": Int(wid) ?? 0]
                    w.merge(worldRecord(from: j.isEmpty ? parseMultipart(r) : j)) { _, new in new }
                    store.worlds[wid] = w
                    store.save("worlds", store.worlds)
                    return (200, withKey("world", w))
                case "DELETE":
                    store.worlds.removeValue(forKey: wid)
                    store.save("worlds", store.worlds)
                    return (200, J())
                default:
                    break
                }
            }
            if sub == "/source_for_author", let w = store.worlds[wid] as? J { return (200, withKey("world", w)) }
            return (200, J())   // likes, plays, achievements, publication_status ...
        }

        // user models
        if p == "/api/v1/user_models" && m == "POST" {
            let id = (store.models.keys.compactMap { Int($0) }.max() ?? 0) + 1
            var mo = j
            mo["id"] = id
            store.models[String(id)] = mo
            store.save("models", store.models)
            return (200, mo)
        }
        if p == "/api/v1/user_models" {
            let d: J = ["user_models": Array(store.models.values), "last_update_timestamp": 1]
            return (200, d)
        }
        if let g = rx(#"/api/v1/user_models/(\d+)"#, p), m == "GET" {
            if let mo = store.models[g[1]] { return (200, mo) }
            return (404, J())
        }
        if p == "/api/v1/splunk" { return (200, J()) }   // telemetry sink

        // Wrapped collections: the client reads these as {"key": [...]} (a bare [] crashes it).
        if p == "/api/v1/store/coin_packs" {
            let d: J = ["coin_packs": [Any]()]
            return (200, d)
        }
        if p == "/api/v1/store/purchased_coin_packs_combined" {
            let d: J = ["coin_grants": [Any](), "purchased_coin_packs": [Any](), "coin_packs": [Any]()]
            return (200, d)
        }
        if p == "/api/v1/building_sets" && m == "GET" {
            let type = URLComponents(string: "http://local" + r.target)?.queryItems?
                .first(where: { $0.name == "attrs_for_type" })?.value ?? ""
            let sets: [J] = type == "purchased_building_set" ? [starterSet()] : []
            let d: J = ["building_sets": sets]
            return (200, d)
        }
        if rx(#"/api/v1/building_sets(/(purchases|real_money_purchases|puzzle_completions))?"#, p) != nil {
            let d: J = ["building_sets": [Any](), "purchased_building_set_ids": [Any](),
                        "subscription_building_sets": [Any](), "last_update_timestamp": 1]
            return (200, d)
        }

        for (pat, body) in wrappedRoutes {
            if rx(pat, r.target) != nil || rx(pat, p) != nil { return (200, body) }
        }
        return (200, "UNHANDLED")
    }

    // MARK: everything else = fake S3 bucket stored in Documents/s3

    private func s3(_ r: Req) -> Resp {
        let rel = (r.path.removingPercentEncoding ?? r.path).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fileURL = Store.s3Dir.appendingPathComponent(rel).standardized
        guard fileURL.path.hasPrefix(Store.s3Dir.standardized.path) else {
            return json(403, J())
        }
        if r.method == "PUT" || r.method == "POST" {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? r.body.write(to: fileURL)
            return json(200, J())
        }
        if let d = try? Data(contentsOf: fileURL) {
            return Resp(code: 200, body: d, ctype: "application/octet-stream")
        }
        let e: J = ["error": "no such file"]
        return json(404, e)
    }
}
