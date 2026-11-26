import Foundation

enum FrigateError: LocalizedError {
    case invalidURL
    case http(Int, String?)
    case unauthorized
    case notFrigate
    case proxyRefused

    var errorDescription: String? {
        switch self {
        case .invalidURL: return L("The server address is not a valid URL.")
        case .http(let code, let detail): return L("Server returned \(code)\(detail.map { ": \($0)" } ?? "").")
        case .unauthorized: return L("Login failed. Check the username and password.")
        case .notFrigate: return L("This address did not respond like a Frigate server.")
        case .proxyRefused: return L("The proxy in front of Frigate refused the connection. If it asks for a client certificate, add one.")
        }
    }
}

/// Thin client for the Frigate HTTP API of one server.
final class FrigateClient: @unchecked Sendable {
    let baseURL: URL
    let session: URLSession
    /// The server's version ("0.18.2-cfa08c5"), once connected.
    var version: String?
    private let decoder = JSONDecoder()

    init(baseURL: URL) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.httpCookieStorage = .shared
        config.httpShouldSetCookies = true
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // The delegate presents a client certificate when the server (its proxy) asks for one.
        self.session = URLSession(configuration: config, delegate: ClientCertificateDelegate.shared, delegateQueue: nil)
    }

    /// Builds a URL relative to the server root, e.g. `api/review`.
    func url(_ path: String, query: [String: String?] = [:]) -> URL {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var comps = URLComponents(url: baseURL.appendingPathComponent(""), resolvingAgainstBaseURL: false)!
        let basePath = comps.path.hasSuffix("/") ? comps.path : comps.path + "/"
        comps.path = basePath + trimmed
        let items = query.compactMap { key, value in value.map { URLQueryItem(name: key, value: $0) } }
        comps.queryItems = items.isEmpty ? nil : items.sorted { $0.name < $1.name }
        return comps.url!
    }

    // MARK: Raw requests

    func data(_ path: String, query: [String: String?] = [:], timeout: TimeInterval? = nil) async throws -> Data {
        var req = URLRequest(url: url(path, query: query))
        if let timeout { req.timeoutInterval = timeout }
        return try await perform(req)
    }

    func get<T: Decodable>(_ type: T.Type, _ path: String, query: [String: String?] = [:]) async throws -> T {
        let data = try await data(path, query: query)
        return try decoder.decode(T.self, from: data)
    }

    @discardableResult
    func post(_ path: String, json: Any) async throws -> Data {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Frigate rejects cookie-authenticated POSTs without this header.
        req.setValue("1", forHTTPHeaderField: "X-CSRF-TOKEN")
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try await perform(req)
    }

    /// Streams a chat answer from Frigate's GenAI chat (/api/chat/completion, newline-delimited JSON).
    /// `messages` is the conversation as Frigate returned it last time, plus the new user message.
    func chat(messages: [[String: Any]]) -> AsyncThrowingStream<[String: Any], Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var req = URLRequest(url: url("api/chat/completion"))
                    req.httpMethod = "POST"
                    req.timeoutInterval = 180
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("1", forHTTPHeaderField: "X-CSRF-TOKEN")
                    req.httpBody = try JSONSerialization.data(withJSONObject: ["messages": messages, "stream": true])
                    let (bytes, response) = try await session.bytes(for: req)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await b in bytes { body.append(b) }
                        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                        let detail = (json?["error"] ?? json?["message"] ?? json?["detail"]) as? String
                        throw http.statusCode == 401 ? FrigateError.unauthorized : FrigateError.http(http.statusCode, detail)
                    }
                    for try await line in bytes.lines {
                        guard let data = line.data(using: .utf8),
                              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// For requests built elsewhere (camera setup): the same checks as every call.
    func performPublic(_ req: URLRequest) async throws -> Data { try await perform(req) }

    private func perform(_ req: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { return data }
        if ClientCertificate.isRefusal(http, body: data) { throw FrigateError.proxyRefused }
        if http.statusCode == 401 || http.statusCode == 403 { throw FrigateError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
                ?? (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
            throw FrigateError.http(http.statusCode, detail)
        }
        return data
    }

    // MARK: Auth and info

    func version(timeout: TimeInterval = 6) async throws -> String {
        let data = try await data("api/version", timeout: timeout)
        guard let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              s.first?.isNumber == true, s.count < 40 else { throw FrigateError.notFrigate }
        return s
    }

    func login(user: String, password: String) async throws {
        do {
            try await post("api/login", json: ["user": user, "password": password])
        } catch FrigateError.http(let code, _) where code == 400 || code == 401 {
            throw FrigateError.unauthorized
        }
    }

    func config() async throws -> FrigateConfig {
        let data = try await data("api/config")
        var config = try decoder.decode(FrigateConfig.self, from: data)
        // Decoding loses the order of live.streams, and its first entry is the default stream.
        for name in config.cameras.keys {
            config.cameras[name]?.liveOrder = JSONKeyOrder.keys(in: data, at: ["cameras", name, "live", "streams"])
        }
        return config
    }
    func stats() async throws -> FrigateStats { try await get(FrigateStats.self, "api/stats") }

    /// Recordings on disk per camera (MB) and what each records per hour (MB), in Frigate's
    /// order. Admins only.
    func cameraStorage() async throws -> [CameraStorage] {
        struct Entry: Decodable { var usage: Double?; var bandwidth: Double? }
        let data = try await data("api/recordings/storage")
        let entries = try decoder.decode([String: Entry].self, from: data)
        let order = JSONKeyOrder.keys(in: data, at: []) ?? entries.keys.sorted()
        return order.compactMap { name in
            entries[name].map { CameraStorage(camera: name, usage: $0.usage ?? 0, bandwidth: $0.bandwidth ?? 0) }
        }
    }

    // MARK: Review

    func reviews(cameras: [String]? = nil, labels: [String]? = nil, zones: [String]? = nil, severity: Severity? = nil,
                 reviewed: Bool? = nil, after: Date? = nil, before: Date? = nil, limit: Int = 100) async throws -> [ReviewItem] {
        var q: [String: String?] = ["limit": String(limit)]
        let cameras = ScreenshotMode.scope(cameras)
        if let cameras, !cameras.isEmpty { q["cameras"] = cameras.joined(separator: ",") }
        if let labels, !labels.isEmpty { q["labels"] = labels.joined(separator: ",") }
        if let zones, !zones.isEmpty { q["zones"] = zones.joined(separator: ",") }
        if let severity { q["severity"] = severity.rawValue }
        if let reviewed { q["reviewed"] = reviewed ? "1" : "0" }
        if let after { q["after"] = String(after.timeIntervalSince1970) }
        if let before { q["before"] = String(before.timeIntervalSince1970) }
        return try await get([ReviewItem].self, "api/review", query: q)
    }

    func reviewSummary() async throws -> ReviewSummary {
        let q: [String: String?] = ["cameras": ScreenshotMode.cameras?.joined(separator: ",")]
        return try await get(ReviewSummary.self, "api/review/summary", query: q)
    }

    /// Days ("yyyy-MM-dd") that have recordings for the cameras, or all cameras.
    func recordingDays(cameras: [String]? = nil) async throws -> Set<String> {
        // Days in the user's time zone; Frigate defaults to UTC.
        var q: [String: String?] = ["timezone": TimeZone.current.identifier]
        let cameras = ScreenshotMode.scope(cameras)
        if let cameras, !cameras.isEmpty { q["cameras"] = cameras.joined(separator: ",") }
        let map = try await get([String: Bool].self, "api/recordings/summary", query: q)
        return Set(map.filter(\.value).keys)
    }

    /// Alert and detection counts per day ("yyyy-MM-dd").
    func reviewDays(cameras: [String]? = nil) async throws -> [String: ReviewSummary.DayCounts] {
        // Days in the user's time zone; Frigate defaults to UTC.
        var q: [String: String?] = ["timezone": TimeZone.current.identifier]
        let cameras = ScreenshotMode.scope(cameras)
        if let cameras, !cameras.isEmpty { q["cameras"] = cameras.joined(separator: ",") }
        let all = try await get([String: ReviewSummary.DayCounts].self, "api/review/summary", query: q)
        return all.filter { $0.key != "last24Hours" }
    }

    func markViewed(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await post("api/reviews/viewed", json: ["ids": ids, "reviewed": true])
    }

    // MARK: Exports

    /// Every export on the server, newest first.
    func exports() async throws -> [FrigateExport] {
        try await get([FrigateExport].self, "api/exports").sorted { $0.date > $1.date }
    }

    /// Through the local proxy, which renames HEVC's `hev1` tag so the video shows.
    func exportVideoURL(_ export: FrigateExport) -> URL { HLSProxy.shared.url(for: exportFileURL(export)) }
    /// The file itself, for downloading.
    func exportFileURL(_ export: FrigateExport) -> URL { url(FrigateExport.servedPath(export.videoPath)) }
    func exportThumbnailURL(_ export: FrigateExport) -> URL? {
        export.thumbPath.isEmpty ? nil : url(FrigateExport.servedPath(export.thumbPath))
    }

    /// Asks Frigate to export a span of recordings; it makes the file in the background.
    /// `caseID`: file it in that case (Frigate 0.18 and later).
    func startExport(camera: String, start: Double, end: Double, name: String, caseID: String? = nil) async throws {
        var body: [String: Any] = ["playback": "realtime", "source": "recordings", "name": name]
        if let caseID { body["export_case_id"] = caseID }
        try await post("api/export/\(camera)/start/\(Int(start.rounded(.down)))/end/\(Int(end.rounded(.up)))", json: body)
    }

    struct ExportItem { let camera: String; let start: Double; let end: Double; let name: String }

    /// Exports from several cameras at once, all in one case: an existing one, or a new one
    /// named `newCaseName` (Frigate 0.18 and later). Returns how many were queued; throws when
    /// none were.
    @discardableResult
    func startExports(_ items: [ExportItem], caseID: String?, newCaseName: String?) async throws -> Int {
        var body: [String: Any] = ["items": items.map {
            ["camera": $0.camera, "start_time": $0.start.rounded(.down), "end_time": $0.end.rounded(.up), "friendly_name": $0.name]
        }]
        if let caseID { body["export_case_id"] = caseID } else if let newCaseName { body["new_case_name"] = newCaseName }
        let data = try await post("api/exports/batch", json: body)
        struct Response: Decodable { var exportIDs: [String]; enum CodingKeys: String, CodingKey { case exportIDs = "export_ids" } }
        let queued = (try? JSONDecoder().decode(Response.self, from: data))?.exportIDs.count ?? items.count
        if queued == 0 { throw FrigateError.http(400, L("No recordings in this span")) }
        return queued
    }

    // MARK: Cases (Frigate 0.18 and later; older servers have none)

    /// The server's cases, newest first; empty where Frigate has no cases.
    func exportCases() async -> [FrigateExportCase] {
        (try? await get([FrigateExportCase].self, "api/cases")) ?? []
    }

    func createExportCase(name: String) async throws -> FrigateExportCase {
        let data = try await post("api/cases", json: ["name": name])
        return try JSONDecoder().decode(FrigateExportCase.self, from: data)
    }

    func renameExportCase(_ id: String, to name: String) async throws {
        try await send("PATCH", "api/cases/\(id)", json: ["name": name])
    }

    /// Removes the case; its exports stay, without a case.
    /// Deletes a case. Its exports stay, outside a case, unless `deletingExports`: then their
    /// videos are deleted from the server too.
    func deleteExportCase(_ id: String, deletingExports: Bool = false) async throws {
        try await send("DELETE", "api/cases/\(id)", query: ["delete_exports": deletingExports ? "true" : nil], json: nil)
    }

    /// Files the exports in a case, or takes them out of theirs (`caseID` nil).
    func moveExports(_ ids: [String], toCase caseID: String?) async throws {
        try await post("api/exports/reassign", json: ["ids": ids, "export_case_id": caseID as Any? ?? NSNull()])
    }

    func renameExport(_ id: String, to name: String) async throws {
        // Frigate 0.15 and later; older versions take the name in the path.
        do {
            try await send("PATCH", "api/export/\(id)/rename", json: ["name": name])
        } catch FrigateError.http(let code, _) where code == 404 || code == 405 {
            try await send("PATCH", "api/export/\(id)/\(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name)", json: [:])
        }
    }

    func deleteExport(_ id: String) async throws {
        // Frigate 0.18 deletes in bulk; earlier versions one at a time.
        do {
            try await post("api/exports/delete", json: ["ids": [id]])
        } catch FrigateError.http(let code, _) where code == 404 || code == 405 {
            try await send("DELETE", "api/export/\(id)", json: nil)
        }
    }

    /// PUT or DELETE with an optional JSON body (POST has `post`).
    @discardableResult
    func sendJSON(_ method: String, _ path: String, json: Any?) async throws -> Data {
        try await send(method, path, json: json)
    }

    /// A POST that may take minutes on the server (generating examples).
    @discardableResult
    func postLong(_ path: String, json: Any) async throws -> Data {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-CSRF-TOKEN")
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try await perform(req)
    }

    @discardableResult
    private func send(_ method: String, _ path: String, query: [String: String?] = [:], json: Any?) async throws -> Data {
        var req = URLRequest(url: url(path, query: query))
        req.httpMethod = method
        req.setValue("1", forHTTPHeaderField: "X-CSRF-TOKEN")
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        return try await perform(req)
    }

    /// Starts a manual ("on demand") recording, as Frigate's live view does: an event without an
    /// end, kept with its recording. Returns its id, for `endEvent`. Admin only.
    func startManualRecording(camera: String) async throws -> String {
        let data = try await post("api/events/\(camera)/on_demand/create",
                                  json: ["include_recording": true, "duration": NSNull()])
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["success"] as? Bool == true, let id = obj["event_id"] as? String else {
            throw FrigateError.http(500, (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String)
        }
        return id
    }

    // MARK: Server settings

    /// The running config as plain JSON, for the settings screens (they read nested keys and
    /// send back only what changed).
    func rawConfig() async throws -> [String: Any] {
        let data = try await data("api/config")
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FrigateError.notFrigate }
        return obj
    }

    /// The signed-in user's role ("admin", "viewer" or a custom role); nil when Frigate runs
    /// without authentication, which makes everyone an admin.
    func role() async -> String? {
        guard let data = try? await data("api/profile"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["role"] as? String
    }

    /// Changes Frigate's config file as its own settings pages do (PUT /api/config/set): `data`
    /// holds only the changed keys, nested from the root. With an `updateTopic` the change
    /// applies at once; otherwise, with `requiresRestart`, after a restart. Admin only.
    func setConfig(_ data: [String: Any], requiresRestart: Bool, updateTopic: String?) async throws {
        var body: [String: Any] = ["requires_restart": requiresRestart ? 1 : 0, "config_data": data]
        if let updateTopic { body["update_topic"] = updateTopic }
        let reply = try await send("PUT", "api/config/set", json: body)
        if let obj = try? JSONSerialization.jsonObject(with: reply) as? [String: Any], obj["success"] as? Bool == false {
            throw FrigateError.http(400, obj["message"] as? String)
        }
    }

    /// The config file as it is on disk (YAML). Admin only.
    func rawConfigText() async throws -> String {
        let data = try await data("api/config/raw")
        // Frigate sends it as a JSON string (text/plain header, JSON body); older versions as plain text.
        if let s = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String { return s }
        return String(decoding: data, as: UTF8.self)
    }

    /// Writes the config file after Frigate has checked it; with `restart` Frigate restarts to use it.
    /// Throws with Frigate's message ("Line 66: cameras -> carport -> … - Extra inputs are not permitted").
    func saveRawConfig(_ text: String, restart: Bool) async throws {
        var req = URLRequest(url: url("api/config/save", query: ["save_option": restart ? "restart" : "saveonly"]))
        req.httpMethod = "POST"
        req.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-CSRF-TOKEN")
        req.timeoutInterval = 60
        req.httpBody = Data(text.utf8)
        let data = try await perform(req)
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["success"] as? Bool == false {
            throw FrigateError.http(400, obj["message"] as? String)
        }
    }

    /// Frigate 0.18's profiles ("Thuis", "Weg") and the active one.
    func profiles() async throws -> (profiles: [(name: String, title: String)], active: String?) {
        let data = try await data("api/profiles")
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([], nil) }
        let list = (obj["profiles"] as? [[String: Any]] ?? []).compactMap { p -> (name: String, title: String)? in
            guard let name = p["name"] as? String else { return nil }
            let friendly = (p["friendly_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return (name, friendly ?? FrigateFormat.prettyName(name))
        }
        return (list, obj["active_profile"] as? String)
    }

    /// Activates a profile on the server, or none with nil (Frigate 0.18, admin only), as
    /// Frigate's own menu does: PUT /api/camera/*/set/profile.
    func setProfile(_ name: String?) async throws {
        try await send("PUT", "api/camera/*/set/profile", json: ["value": name ?? "none"])
    }

    struct User: Decodable, Identifiable, Hashable {
        var username: String
        var role: String?
        var id: String { username }
    }

    func users() async throws -> [User] { try await get([User].self, "api/users") }

    func createUser(_ username: String, password: String, role: String) async throws {
        try await post("api/users", json: ["username": username, "password": password, "role": role])
    }

    func deleteUser(_ username: String) async throws {
        try await send("DELETE", "api/users/\(username)", json: nil)
    }

    func setPassword(_ username: String, password: String) async throws {
        try await send("PUT", "api/users/\(username)/password", json: ["password": password])
    }

    func setRole(_ username: String, role: String) async throws {
        try await send("PUT", "api/users/\(username)/role", json: ["role": role])
    }

    /// Restarts Frigate (admin only); it is unreachable for half a minute or so.
    func restart() async throws {
        try await post("api/restart", json: [:])
    }

    func endEvent(_ id: String) async throws {
        try await send("PUT", "api/events/\(id)/end", json: ["end_time": Int(Date().timeIntervalSince1970.rounded(.up))])
    }

    func deleteReviews(_ ids: [String]) async throws {
        try await post("api/reviews/delete", json: ["ids": ids])
    }

    func motionActivity(cameras: [String], after: Date, before: Date, scale: Int) async throws -> [MotionActivity] {
        try await get([MotionActivity].self, "api/review/activity/motion", query: [
            "cameras": cameras.joined(separator: ","),
            "after": String(Int(after.timeIntervalSince1970)),
            "before": String(Int(before.timeIntervalSince1970)),
            "scale": String(scale),
        ])
    }

    /// Motion per camera. Frigate merges cameras when several are requested at once,
    /// so this asks for each camera separately.
    func motionActivityByCamera(_ cameras: [String], after: Date, before: Date, scale: Int) async -> [String: [MotionActivity]] {
        await withTaskGroup(of: (String, [MotionActivity]).self) { group in
            for cam in cameras {
                group.addTask {
                    (cam, (try? await self.motionActivity(cameras: [cam], after: after, before: before, scale: scale)) ?? [])
                }
            }
            var out: [String: [MotionActivity]] = [:]
            for await (cam, items) in group { out[cam] = items }
            return out
        }
    }

    // MARK: Events

    /// Fetches events one by one: Frigate ignores an id filter on /api/events and would
    /// return the latest events of every camera instead.
    func events(ids: [String]) async throws -> [FrigateEvent] {
        guard !ids.isEmpty else { return [] }
        return await withTaskGroup(of: FrigateEvent?.self) { group in
            for id in ids.prefix(20) {
                group.addTask { try? await self.get(FrigateEvent.self, "api/events/\(id)") }
            }
            var out: [FrigateEvent] = []
            for await e in group { if let e { out.append(e) } }
            return out.sorted { $0.startTime < $1.startTime }
        }
    }

    /// The latest tracked objects per label, with each label's total count (Explore page).
    func exploreEvents(limit: Int = 10) async throws -> [ExploreEvent] {
        try await get([ExploreEvent].self, "api/events/explore", query: ["limit": String(limit)])
    }

    enum EventSort: String { case newest = "date_desc", oldest = "date_asc", score = "score_desc" }

    /// Tracked objects matching the filters, as Frigate's Explore search does.
    func searchEvents(cameras: [String]? = nil, labels: [String]? = nil, zones: [String]? = nil, subLabels: [String]? = nil,
                      plate: String? = nil,
                      after: Date? = nil, before: Date? = nil, sort: EventSort = .newest, limit: Int = 50) async throws -> [FrigateEvent] {
        var q: [String: String?] = ["limit": String(limit), "sort": sort.rawValue, "include_thumbnails": "0"]
        let cameras = ScreenshotMode.scope(cameras)
        if let cameras, !cameras.isEmpty { q["cameras"] = cameras.joined(separator: ",") }
        if let labels, !labels.isEmpty { q["labels"] = labels.joined(separator: ",") }
        if let zones, !zones.isEmpty { q["zones"] = zones.joined(separator: ",") }
        if let subLabels, !subLabels.isEmpty { q["sub_labels"] = subLabels.joined(separator: ",") }
        if let plate { q["recognized_license_plate"] = plate }
        if let after { q["after"] = String(after.timeIntervalSince1970) }
        if let before { q["before"] = String(before.timeIntervalSince1970) }
        return try await get([FrigateEvent].self, "api/events", query: q)
    }

    /// Where a semantic search looks: the objects' pictures, their descriptions, or both.
    enum SearchSource: String, CaseIterable { case thumbnail, description }

    /// Frigate's semantic search (/api/events/search), as Explore runs it: by text (`query`), or
    /// for objects that look like the one with `similarTo`. Best match first; each result carries
    /// its `searchDistance`. Needs semantic_search to be on.
    func semanticSearch(query: String? = nil, similarTo: String? = nil, sources: Set<SearchSource> = [.thumbnail, .description],
                        cameras: [String]? = nil, labels: [String]? = nil, zones: [String]? = nil, subLabels: [String]? = nil,
                        plate: String? = nil, after: Date? = nil, before: Date? = nil, limit: Int = 100) async throws -> [FrigateEvent] {
        var q: [String: String?] = ["limit": String(limit), "include_thumbnails": "0", "timezone": TimeZone.current.identifier]
        if let similarTo {
            q["event_id"] = similarTo
            q["search_type"] = "similarity"
        } else {
            q["query"] = query
            q["search_type"] = SearchSource.allCases.filter { sources.contains($0) }.map(\.rawValue).joined(separator: ",")
        }
        let cameras = ScreenshotMode.scope(cameras)
        if let cameras, !cameras.isEmpty { q["cameras"] = cameras.joined(separator: ",") }
        if let labels, !labels.isEmpty { q["labels"] = labels.joined(separator: ",") }
        if let zones, !zones.isEmpty { q["zones"] = zones.joined(separator: ",") }
        if let subLabels, !subLabels.isEmpty { q["sub_labels"] = subLabels.joined(separator: ",") }
        if let plate { q["recognized_license_plate"] = plate }
        if let after { q["after"] = String(after.timeIntervalSince1970) }
        if let before { q["before"] = String(before.timeIntervalSince1970) }
        return try await get([FrigateEvent].self, "api/events/search", query: q)
    }

    /// Replaces a tracked object's description (admin only).
    func setDescription(eventID: String, _ text: String) async throws {
        try await post("api/events/\(eventID)/description", json: ["description": text])
    }

    /// Asks GenAI for a new description, from the snapshot or from the thumbnails it collected
    /// (admin only). The new text arrives later, as Frigate's web UI says.
    func regenerateDescription(eventID: String, fromSnapshot: Bool) async throws {
        try await send("PUT", "api/events/\(eventID)/description/regenerate",
                       query: ["source": fromSnapshot ? "snapshot" : "thumbnails"], json: nil)
    }

    /// One tracked object, fresh (e.g. its description).
    func event(id: String) async throws -> FrigateEvent { try await get(FrigateEvent.self, "api/events/\(id)") }

    func trackedLabels() async throws -> [String] { try await get([String].self, "api/labels") }
    func subLabels() async throws -> [String] { try await get([String].self, "api/sub_labels") }
    /// Plates Frigate's license plate recognition has read.
    func recognizedPlates() async throws -> [String] { try await get([String].self, "api/recognized_license_plates") }

    /// The review item an object belongs to, for playing its video.
    func review(forEvent id: String) async throws -> ReviewItem {
        await withReviewedStatus(try await get(ReviewItem.self, "api/review/event/\(id)"))
    }

    /// A single review item, with its reviewed flag.
    func review(id: String) async throws -> ReviewItem {
        await withReviewedStatus(try await get(ReviewItem.self, "api/review/\(id)"))
    }

    /// Single-item endpoints have no reviewed flag; read it from the list around the item's start.
    private func withReviewedStatus(_ item: ReviewItem) async -> ReviewItem {
        let listed = try? await get([ReviewItem].self, "api/review", query: [
            "cameras": item.camera, "limit": "20",
            "after": String(item.startTime - 1), "before": String(item.startTime + 1),
        ])
        return listed?.first { $0.id == item.id } ?? item
    }

    func activeEvents() async throws -> [FrigateEvent] {
        try await get([FrigateEvent].self, "api/events", query: ["in_progress": "1", "limit": "100"])
    }

    func timeline(sourceId: String) async throws -> [TimelineEntry] {
        try await get([TimelineEntry].self, "api/timeline", query: ["source_id": sourceId])
    }

    func recordings(camera: String, after: Date, before: Date) async throws -> [RecordingSegment] {
        try await get([RecordingSegment].self, "api/\(camera)/recordings", query: [
            "after": String(Int(after.timeIntervalSince1970)),
            "before": String(Int(before.timeIntervalSince1970)),
        ])
    }

    // MARK: Media URLs

    func latestImageURL(camera: String, height: Int? = nil) -> URL {
        if let t = ScreenshotMode.liveTime {
            return url("api/\(camera)/recordings/\(Int(t))/snapshot.jpg", query: ["height": height.map(String.init)])
        }
        return url("api/\(camera)/latest.jpg", query: ["height": height.map(String.init)])
    }

    func mjpegURL(camera: String, height: Int = 720) -> URL {
        url("api/\(camera)", query: ["height": String(height)])
    }

    func thumbnailURL(for event: FrigateEvent) -> URL { url("api/events/\(event.id)/thumbnail.webp") }

    /// Snapshot of an object with its bounding box drawn in.
    func snapshotURL(for event: FrigateEvent) -> URL { url("api/events/\(event.id)/snapshot.jpg", query: ["bbox": "1"]) }
    /// The same snapshot without the box: a still of the scene, e.g. while its video loads.
    func cleanSnapshotURL(for event: FrigateEvent) -> URL { url("api/events/\(event.id)/snapshot.jpg") }

    func thumbnailURL(for review: ReviewItem) -> URL? {
        review.thumbnailPath.map { url($0) }
    }

    /// HLS playlist for a recording range, routed through the local proxy so HEVC plays.
    /// `playlistStart`: seconds in where the player begins, without loading what comes before.
    func vodURL(camera: String, start: Double, end: Double, playlistStart: Double? = nil) -> URL {
        HLSProxy.shared.url(for: url("vod/\(camera)/start/\(Int(start.rounded(.down)))/end/\(Int(end.rounded(.up)))/index.m3u8"),
                            playlistStart: playlistStart)
    }

    /// A short clip (an event, an object) to play. Frigate 0.17 and later cut `/vod/clip` at
    /// each recording segment: the first piece is only the seconds up to the next segment
    /// (3 s, 1.5 MB in a test) where `/vod` sends one long first piece (13 s, 6.5 MB), which on
    /// a remote connection is seconds before the video shows. Frigate's own web app uses it.
    func clipVODURL(camera: String, start: Double, end: Double) -> URL {
        guard servesClipVOD else { return vodURL(camera: camera, start: start, end: end) }
        return HLSProxy.shared.url(for: url("vod/clip/\(camera)/start/\(Int(start.rounded(.down)))/end/\(Int(end.rounded(.up)))/index.m3u8"))
    }

    private var servesClipVOD: Bool { versionAtLeast(0, 17) }

    /// Cases for exports came with Frigate 0.18.
    var servesCases: Bool { versionAtLeast(0, 18) }

    private func versionAtLeast(_ major: Int, _ minor: Int) -> Bool {
        let parts = (version ?? "").split(separator: "-").first?.split(separator: ".").compactMap { Int($0) } ?? []
        guard parts.count >= 2 else { return false }
        return parts[0] > major || (parts[0] == major && parts[1] >= minor)
    }

    func clipURL(camera: String, start: Double, end: Double) -> URL {
        url("api/\(camera)/start/\(Int(start.rounded(.down)))/end/\(Int(end.rounded(.up)))/clip.mp4")
    }

    /// Names of the server's go2rtc streams; empty when Frigate runs without go2rtc restreams.
    func go2rtcStreams() async throws -> Set<String> {
        Set(try await get([String: AnyJSON].self, "api/go2rtc/streams").keys)
    }

    /// Whether a go2rtc stream can receive audio (a camera speaker), like Frigate's web UI
    /// checks: one of its producers offers "audio, sendonly".
    func supportsTwoWayAudio(stream: String) async -> Bool {
        struct Info: Decodable {
            struct Producer: Decodable { let medias: [String]? }
            let producers: [Producer]?
        }
        guard let info = try? await get(Info.self, "api/go2rtc/streams/\(stream)") else { return false }
        return (info.producers ?? []).contains { ($0.medias ?? []).contains { $0.contains("audio, sendonly") } }
    }

    /// Websocket version of a server path, e.g. `ws` for Frigate's event feed.
    func socketURL(_ path: String, query: [String: String?] = [:]) -> URL {
        var comps = URLComponents(url: url(path, query: query), resolvingAgainstBaseURL: false)!
        comps.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        return comps.url!
    }

    /// Websocket URL of the go2rtc MSE endpoint proxied by Frigate.
    func liveSocketURL(stream: String, mode: String) -> URL {
        var comps = URLComponents(url: url("live/\(mode)/api/ws", query: ["src": stream]), resolvingAgainstBaseURL: false)!
        comps.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        return comps.url!
    }

    /// Downloads a file to a temporary location with the given name. `progress` gets the bytes
    /// received and expected (0 when the server does not say) as they come in.
    func download(_ url: URL, fileName: String, progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> URL {
        let delegate = progress.map { DownloadProgress(report: $0) }
        let (tmp, response) = try await session.download(from: url, delegate: delegate)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FrigateError.http(http.statusCode, nil)
        }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        if dest.pathExtension == "mp4" { MP4Patch.patchFile(at: dest) }
        return dest
    }
}


/// Reports a download's progress from its task's byte counts.
final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Int64, Int64) -> Void
    private var observation: NSKeyValueObservation?

    init(report: @escaping @Sendable (Int64, Int64) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.observe(\.countOfBytesReceived, options: [.new]) { [report] task, _ in
            report(task.countOfBytesReceived, max(0, task.countOfBytesExpectedToReceive))
        }
    }
}
