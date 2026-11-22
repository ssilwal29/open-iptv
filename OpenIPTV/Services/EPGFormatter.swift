import Foundation
import CryptoKit
import OSLog

private let logger = Logger(subsystem: "com.openiptv.app", category: "EPGFormatter")

// MARK: - Result model

/// A guide entry after AI clean-up. Every field falls back to the raw listing
/// when missing.
struct FormattedProgramme: Codable, Hashable {
    let title: String
    let episode: String?
    let genre: String?
    let summary: String?
    let tags: [String]
    var savedAt: Date = .now
}

/// What views render for a programme: AI-formatted when available, raw
/// otherwise.
struct EPGDisplay: Equatable {
    let title: String
    let episode: String?
    let genre: String?
    let summary: String
    let tags: [String]
    let isFormatted: Bool
}

// MARK: - Prompt + parsing (pure, unit-tested)

enum EPGFormatterPrompt {
    /// Bump when the prompt or schema changes so cached results are redone.
    static let version = "v1"

    static let allowedTags = ["Live", "New", "Repeat", "Premiere", "Final"]

    static let system = """
    You clean up TV guide (EPG) entries supplied by IPTV providers. For every input \
    programme return one output with the same id.

    - title: the programme's proper name in natural title case. Remove channel names, \
    quality or status markers (HD, FHD, UHD, 4K, [LIVE], (NEW), *, |), ratings, \
    season/episode codes, dates and repeated punctuation. Keep the original language — \
    never translate. Never invent or guess a different name; if unsure keep the input \
    wording with only casing and clutter fixed.
    - episode: "S2 E5" when season and episode are both given, "Episode 12" when only an \
    episode number is given, otherwise null. Only use numbers present in the input.
    - genre: one of News, Sport, Film, Series, Kids, Documentary, Music, Entertainment, \
    Lifestyle, Religion — only when clearly implied, otherwise null.
    - summary: the description rewritten as at most two plain sentences in the same \
    language, without adding facts. null when there is no meaningful description.
    - tags: zero to three of Live, New, Repeat, Premiere, Final, only when the input says so.
    """

    /// Strict JSON schema for structured output.
    static var schema: [String: Any] {
        let nullableString: [String: Any] = ["type": ["string", "null"]]
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["programmes"],
            "properties": [
                "programmes": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["id", "title", "episode", "genre", "summary", "tags"],
                        "properties": [
                            "id": ["type": "string"],
                            "title": ["type": "string"],
                            "episode": nullableString,
                            "genre": nullableString,
                            "summary": nullableString,
                            "tags": ["type": "array", "items": ["type": "string", "enum": allowedTags]]
                        ]
                    ]
                ]
            ]
        ]
    }

    struct InputItem: Encodable, Equatable {
        let id: String
        let title: String
        let description: String
    }

    struct OutputItem: Decodable, Equatable {
        let id: String
        let title: String?
        let episode: String?
        let genre: String?
        let summary: String?
        let tags: [String]?

        enum CodingKeys: String, CodingKey { case id, title, episode, genre, summary, tags }

        init(id: String, title: String?, episode: String?, genre: String?, summary: String?, tags: [String]?) {
            self.id = id
            self.title = title
            self.episode = episode
            self.genre = genre
            self.summary = summary
            self.tags = tags
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.flexibleString(.id)
            title = try? c.decode(String.self, forKey: .title)
            episode = try? c.decode(String.self, forKey: .episode)
            genre = try? c.decode(String.self, forKey: .genre)
            summary = try? c.decode(String.self, forKey: .summary)
            tags = try? c.decode([String].self, forKey: .tags)
        }
    }

    /// Descriptions are clipped: two sentences out never need more than this in.
    static let maxDescriptionCharacters = 600

    static func userMessage(for items: [InputItem]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let json = (try? encoder.encode(["programmes": items])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "Clean up these programmes:\n\(json)"
    }

    /// Accepts `{"programmes":[…]}`, a bare array, or either wrapped in a
    /// Markdown code fence / surrounding prose.
    static func parse(_ content: String) throws -> [OutputItem] {
        let data = OpenRouterClient.jsonPayload(from: content)
        struct Wrapper: Decodable { let programmes: [OutputItem] }
        if let wrapped = try? JSONDecoder().decode(Wrapper.self, from: data) {
            return wrapped.programmes
        }
        do {
            return try JSONDecoder().decode([OutputItem].self, from: data)
        } catch {
            throw OpenRouterClient.ClientError.unreadable("expected a JSON list of programmes")
        }
    }

    /// Validates and clamps one model output. Nil when the title is unusable,
    /// so the raw listing is shown instead.
    static func programme(from output: OutputItem) -> FormattedProgramme? {
        func clean(_ value: String?, max: Int) -> String? {
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.lowercased() != "null" else { return nil }
            return String(trimmed.prefix(max))
        }
        guard let title = clean(output.title, max: 120) else { return nil }
        let tags = (output.tags ?? []).filter { allowedTags.contains($0) }
        return FormattedProgramme(
            title: title,
            episode: clean(output.episode, max: 24),
            genre: clean(output.genre, max: 24),
            summary: clean(output.summary, max: 400),
            tags: Array(tags.prefix(3))
        )
    }

    /// Stable cache key for a raw programme's text.
    static func cacheKey(title: String, description: String) -> String {
        AIFormatterCacheKey.make(version, title, description)
    }
}

/// SHA-256 of the joined parts: the on-disk cache keys for AI-formatted text.
/// Include the prompt version as a part so a prompt change redoes the cache.
enum AIFormatterCacheKey {
    static func make(_ parts: String...) -> String {
        let input = parts.joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Formatter

/// AI clean-up through OpenRouter of guide text (programme titles and
/// descriptions) and of channel and category names.
///
/// Views call `request(_:)` / `requestNames(_:kind:)` for what they're about
/// to show and render `display(for:)` / `displayName(_:kind:)`, which return
/// the formatted version once it arrives (this object is `@Observable`, so
/// they update automatically). Requests are coalesced into batches (one kind
/// per batch, each with its own prompt), deduplicated by text, and cached on
/// disk, so a text is sent at most once. Both kinds share the key, model,
/// pause state, session cap and progress.
@MainActor
@Observable
final class EPGFormatter {
    static let shared = EPGFormatter()

    // MARK: Settings

    private enum Keys {
        static let enabled = "epgAI.enabled"
        static let namesEnabled = "epgAI.names"
        static let model = "epgAI.model"
        static let keychainService = "io.OpenIPTV.openrouter"
        static let keychainAccount = "apiKey"
        /// Launch environment variable a Simulator build imports the key from.
        static let launchEnvironmentKey = "OPENROUTER_API_KEY"
    }

    private(set) var isEnabled: Bool
    /// Channel/category name clean-up; on by default, applies only while
    /// `isEnabled`.
    private(set) var namesEnabled: Bool
    private(set) var model: String
    /// Last 4 characters of the saved key, for display. Nil when no key.
    private(set) var apiKeyHint: String?

    var hasAPIKey: Bool { apiKeyHint != nil }
    var isActive: Bool { isEnabled && hasAPIKey }
    private var showsNames: Bool { isEnabled && namesEnabled }

    // MARK: Results + progress

    private(set) var results: [String: FormattedProgramme] = [:]
    private(set) var nameResults: [String: FormattedName] = [:]

    /// Counters for the current (or last) run — a run starts when work arrives
    /// while idle and ends when the queue drains.
    private(set) var runTotal = 0
    private(set) var runCompleted = 0
    private(set) var runFailed = 0
    private(set) var isRunning = false
    private(set) var lastError: String?
    /// Set after a fatal error, repeated failures or the session cap; cleared
    /// by `resume()` or a settings change.
    private(set) var isPaused = false
    private(set) var sessionTokens = 0
    private(set) var sessionSent = 0

    var runFraction: Double {
        runTotal == 0 ? 0 : Double(runCompleted + runFailed) / Double(runTotal)
    }

    var cachedCount: Int { results.count + nameResults.count }

    // MARK: Tuning

    private static let programmeBatchSize = 25
    /// Names are short, so more fit in one request.
    private static let nameBatchSize = 40
    private static let maxConcurrentRequests = 2
    private static let debounce: Duration = .milliseconds(400)
    /// Upper bound on items (programmes + names) sent per app session — a
    /// guard against an unexpected loop running up the user's OpenRouter bill.
    static let sessionLimit = 3000
    private static let maxCachedProgrammes = 5000
    private static let maxCachedNames = 10000

    // MARK: Queue state (not observed)

    private enum Job {
        case programme(key: String, listing: EPGListing)
        case name(key: String, raw: String, kind: NameKind)

        var key: String {
            switch self {
            case .programme(let key, _), .name(let key, _, _): return key
            }
        }

        var isName: Bool {
            if case .name = self { return true }
            return false
        }
    }

    @ObservationIgnored private var pending: [Job] = []
    @ObservationIgnored private var queuedKeys = Set<String>()
    @ObservationIgnored private var failedKeys = Set<String>()
    @ObservationIgnored private var activeRequests = 0
    @ObservationIgnored private var consecutiveFailures = 0
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var programmesDirty = false
    @ObservationIgnored private var namesDirty = false

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.bool(forKey: Keys.enabled)
        namesEnabled = defaults.object(forKey: Keys.namesEnabled) as? Bool ?? true
        model = defaults.string(forKey: Keys.model) ?? OpenRouterClient.defaultModel
        #if targetEnvironment(simulator)
        Self.importLaunchKey(from: ProcessInfo.processInfo.environment)
        #endif
        apiKeyHint = Self.readKey().map(Self.hint(for:))
        // Loaded up front (small files) rather than lazily from `display`,
        // which runs during view updates where mutating state is unsafe.
        results = Self.loadCache(Self.programmeCacheURL, version: EPGFormatterPrompt.version)
        nameResults = Self.loadCache(Self.nameCacheURL, version: ChannelNamePrompt.version)
    }

    // MARK: - Public API

    /// Formatted text when available (and the feature is on), raw otherwise.
    func display(for listing: EPGListing) -> EPGDisplay {
        if isEnabled {
            let key = EPGFormatterPrompt.cacheKey(title: listing.title, description: listing.description)
            if let formatted = results[key] {
                return EPGDisplay(
                    title: formatted.title,
                    episode: formatted.episode,
                    genre: formatted.genre,
                    summary: formatted.summary ?? listing.description,
                    tags: formatted.tags,
                    isFormatted: true
                )
            }
        }
        return EPGDisplay(
            title: listing.title,
            episode: nil,
            genre: nil,
            summary: listing.description,
            tags: [],
            isFormatted: false
        )
    }

    /// The cleaned-up name when available (and name clean-up is on), the raw
    /// name otherwise.
    func displayName(_ raw: String, kind: NameKind) -> NameDisplay {
        guard showsNames, let formatted = nameResults[ChannelNamePrompt.cacheKey(kind: kind, name: raw)] else {
            return .raw(raw)
        }
        return ChannelNamePrompt.display(for: formatted)
    }

    /// Queues programmes for formatting. Cheap to call repeatedly: cached,
    /// queued, in-flight and failed programmes are skipped.
    func request(_ listings: [EPGListing]) {
        guard isActive, !isPaused else { return }
        enqueue(listings.compactMap { listing in
            listing.title.isEmpty ? nil : .programme(
                key: EPGFormatterPrompt.cacheKey(title: listing.title, description: listing.description),
                listing: listing
            )
        })
    }

    /// Queues channel or category names for clean-up. Cheap to call
    /// repeatedly, like `request(_:)`.
    func requestNames(_ names: [String], kind: NameKind) {
        guard isActive, namesEnabled, !isPaused else { return }
        enqueue(names.compactMap { raw in
            raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .name(
                key: ChannelNamePrompt.cacheKey(kind: kind, name: raw),
                raw: raw,
                kind: kind
            )
        })
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Keys.enabled)
        if enabled {
            unpause()
        } else {
            cancelQueue()
        }
    }

    func setNamesEnabled(_ enabled: Bool) {
        namesEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Keys.namesEnabled)
        if enabled {
            unpause()
        } else {
            cancelQueue(where: \.isName)
        }
    }

    func setModel(_ newModel: String) {
        let trimmed = newModel.trimmingCharacters(in: .whitespacesAndNewlines)
        model = trimmed.isEmpty ? OpenRouterClient.defaultModel : trimmed
        UserDefaults.standard.set(model, forKey: Keys.model)
        unpause()
    }

    /// Stores the key in the Keychain. Throws when the Keychain refuses it
    /// (e.g. an unsigned build), so the caller can say so instead of showing
    /// a key that isn't there.
    func setAPIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try KeychainHelper.save(Data(trimmed.utf8), service: Keys.keychainService, account: Keys.keychainAccount)
        apiKeyHint = Self.hint(for: trimmed)
        unpause()
    }

    func removeAPIKey() {
        KeychainHelper.delete(service: Keys.keychainService, account: Keys.keychainAccount)
        apiKeyHint = nil
        cancelQueue()
    }

    /// Clears a pause (after the user fixed the cause) and forgets failures so
    /// those items are tried again.
    func resume() {
        unpause()
    }

    func clearCache() {
        results = [:]
        nameResults = [:]
        failedKeys.removeAll()
        saveTask?.cancel()
        programmesDirty = false
        namesDirty = false
        for url in [Self.programmeCacheURL, Self.nameCacheURL].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Formats one sample programme and returns the cleaned title. Not cached.
    func testConnection() async throws -> String {
        guard let key = Self.readKey() else { throw OpenRouterClient.ClientError.invalidKey }
        let client = OpenRouterClient(apiKey: key, model: model)
        let sample = EPGFormatterPrompt.InputItem(
            id: "0",
            title: "BBC NEWS AT TEN [HD] (S12E45) *LIVE*",
            description: "THE LATEST NATIONAL AND INTERNATIONAL NEWS, WITH REPORTS FROM BBC CORRESPONDENTS AROUND THE WORLD."
        )
        let (content, usage) = try await client.complete(
            system: EPGFormatterPrompt.system,
            user: EPGFormatterPrompt.userMessage(for: [sample]),
            schema: EPGFormatterPrompt.schema,
            maxTokens: 400
        )
        sessionTokens += usage?.total ?? 0
        guard let output = try EPGFormatterPrompt.parse(content).first,
              let programme = EPGFormatterPrompt.programme(from: output)
        else { throw OpenRouterClient.ClientError.unreadable("no programme returned") }
        return programme.title
    }

    // MARK: - Queue

    private func enqueue(_ jobs: [Job]) {
        var added = 0
        for job in jobs {
            let key = job.key
            guard results[key] == nil, nameResults[key] == nil,
                  !queuedKeys.contains(key), !failedKeys.contains(key)
            else { continue }
            queuedKeys.insert(key)
            pending.append(job)
            added += 1
        }
        guard added > 0 else { return }
        if !isRunning {
            runTotal = 0
            runCompleted = 0
            runFailed = 0
        }
        runTotal += added
        isRunning = true
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard let self else { return }
            self.flushTask = nil
            self.drain()
        }
    }

    private func drain() {
        while activeRequests < Self.maxConcurrentRequests, !pending.isEmpty, !isPaused, isActive {
            if sessionSent >= Self.sessionLimit {
                pause(String(localized: "Paused after \(Self.sessionLimit) items this session to limit cost. Choose Resume to continue."))
                return
            }
            // One kind per batch (each has its own prompt): the oldest job's.
            let names = pending[0].isName
            let limit = min(names ? Self.nameBatchSize : Self.programmeBatchSize, Self.sessionLimit - sessionSent)
            var selected: [Job] = []
            var rest: [Job] = []
            for job in pending {
                if job.isName == names, selected.count < limit {
                    selected.append(job)
                } else {
                    rest.append(job)
                }
            }
            pending = rest
            let batch = selected
            sessionSent += batch.count
            activeRequests += 1
            Task { [weak self] in
                await self?.send(batch)
                guard let self else { return }
                self.activeRequests -= 1
                self.drain()
                self.updateRunning()
            }
        }
        updateRunning()
    }

    private func send(_ batch: [Job]) async {
        guard let apiKey = Self.readKey() else {
            fail(batch)
            return
        }
        let client = OpenRouterClient(apiKey: apiKey, model: model)

        do {
            let completed = batch.first?.isName == true
                ? try await formatNames(batch, client: client)
                : try await formatProgrammes(batch, client: client)
            runCompleted += completed
            runFailed += batch.count - completed
            consecutiveFailures = 0
            lastError = nil
            scheduleSave()
        } catch let error as OpenRouterClient.ClientError {
            switch error {
            case .rateLimited(let retryAfter):
                // Put the batch back and wait before the next drain.
                pending.insert(contentsOf: batch, at: 0)
                sessionSent -= batch.count
                lastError = error.localizedDescription
                try? await Task.sleep(for: .seconds(min(max(retryAfter ?? 5, 1), 60)))
            default:
                fail(batch)
                if error.isFatal {
                    pause(error.localizedDescription)
                } else {
                    recordFailure(error.localizedDescription)
                }
            }
        } catch {
            fail(batch)
            recordFailure(error.localizedDescription)
        }
    }

    /// Sends one batch of programmes and stores the results. Returns how many
    /// came back usable; the rest are marked failed.
    private func formatProgrammes(_ batch: [Job], client: OpenRouterClient) async throws -> Int {
        let entries: [(key: String, listing: EPGListing)] = batch.compactMap {
            if case .programme(let key, let listing) = $0 { return (key, listing) }
            return nil
        }
        let items = entries.enumerated().map { index, entry in
            EPGFormatterPrompt.InputItem(
                id: String(index),
                title: entry.listing.title,
                description: String(entry.listing.description.prefix(EPGFormatterPrompt.maxDescriptionCharacters))
            )
        }
        let (content, usage) = try await client.complete(
            system: EPGFormatterPrompt.system,
            user: EPGFormatterPrompt.userMessage(for: items),
            schema: EPGFormatterPrompt.schema
        )
        sessionTokens += usage?.total ?? 0
        let outputs = try EPGFormatterPrompt.parse(content)
        let byId = Dictionary(outputs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var updated = results
        var completed = 0
        for (index, entry) in entries.enumerated() {
            queuedKeys.remove(entry.key)
            if let output = byId[String(index)], let programme = EPGFormatterPrompt.programme(from: output) {
                updated[entry.key] = programme
                completed += 1
            } else {
                failedKeys.insert(entry.key)
            }
        }
        results = updated
        programmesDirty = true
        return completed
    }

    /// Sends one batch of names and stores the results. Returns how many came
    /// back usable; the rest are marked failed.
    private func formatNames(_ batch: [Job], client: OpenRouterClient) async throws -> Int {
        let entries: [(key: String, raw: String, kind: NameKind)] = batch.compactMap {
            if case .name(let key, let raw, let kind) = $0 { return (key, raw, kind) }
            return nil
        }
        let items = entries.enumerated().map { index, entry in
            ChannelNamePrompt.InputItem(id: String(index), kind: entry.kind, name: entry.raw)
        }
        let (content, usage) = try await client.complete(
            system: ChannelNamePrompt.system,
            user: ChannelNamePrompt.userMessage(for: items),
            schema: ChannelNamePrompt.schema,
            schemaName: ChannelNamePrompt.schemaName
        )
        sessionTokens += usage?.total ?? 0
        let outputs = try ChannelNamePrompt.parse(content)
        let byId = Dictionary(outputs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var updated = nameResults
        var completed = 0
        for (index, entry) in entries.enumerated() {
            queuedKeys.remove(entry.key)
            if let output = byId[String(index)],
               let name = ChannelNamePrompt.formattedName(from: output, kind: entry.kind) {
                updated[entry.key] = name
                completed += 1
            } else {
                failedKeys.insert(entry.key)
            }
        }
        nameResults = updated
        namesDirty = true
        return completed
    }

    private func fail(_ batch: [Job]) {
        for job in batch {
            queuedKeys.remove(job.key)
            failedKeys.insert(job.key)
        }
        runFailed += batch.count
    }

    private func recordFailure(_ message: String) {
        logger.error("AI formatting failed: \(message, privacy: .public)")
        lastError = message
        consecutiveFailures += 1
        if consecutiveFailures >= 3 {
            pause(String(localized: "Paused after repeated errors: \(message)"))
        }
    }

    private func pause(_ message: String) {
        logger.error("AI formatting paused: \(message, privacy: .public)")
        isPaused = true
        lastError = message
        cancelQueue(countAsFailed: true)
    }

    private func unpause() {
        isPaused = false
        lastError = nil
        consecutiveFailures = 0
        sessionSent = 0
        failedKeys.removeAll()
    }

    /// Drops queued work (all of it, or the jobs matching `shouldDrop`).
    /// Counted as failed only when an error caused it, not when the user
    /// switched something off.
    private func cancelQueue(countAsFailed: Bool = false, where shouldDrop: (Job) -> Bool = { _ in true }) {
        let dropped = pending.filter(shouldDrop)
        pending.removeAll(where: shouldDrop)
        if pending.isEmpty {
            flushTask?.cancel()
            flushTask = nil
        }
        if countAsFailed { runFailed += dropped.count } else { runTotal -= dropped.count }
        for job in dropped { queuedKeys.remove(job.key) }
        updateRunning()
    }

    private func updateRunning() {
        let running = !pending.isEmpty || activeRequests > 0
        if isRunning != running { isRunning = running }
    }

    // MARK: - Disk cache

    private struct CacheFile<Entry: Codable>: Codable {
        var version: String
        var entries: [String: Entry]
    }

    private static func cacheURL(_ fileName: String) -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(fileName)
    }

    private static var programmeCacheURL: URL? { cacheURL("EPGFormatCache.json") }
    private static var nameCacheURL: URL? { cacheURL("NameFormatCache.json") }

    private static func loadCache<Entry: Codable>(_ url: URL?, version: String) -> [String: Entry] {
        guard let url,
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(CacheFile<Entry>.self, from: data),
              file.version == version
        else { return [:] }
        return file.entries
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            // Caches can be purged by tvOS at any time; losing them only costs a re-format.
            if self.programmesDirty {
                self.programmesDirty = false
                if self.results.count > Self.maxCachedProgrammes {
                    self.results = Self.trimmed(self.results, to: Self.maxCachedProgrammes, savedAt: \.savedAt)
                }
                Self.write(CacheFile(version: EPGFormatterPrompt.version, entries: self.results), to: Self.programmeCacheURL)
            }
            if self.namesDirty {
                self.namesDirty = false
                if self.nameResults.count > Self.maxCachedNames {
                    self.nameResults = Self.trimmed(self.nameResults, to: Self.maxCachedNames, savedAt: \.savedAt)
                }
                Self.write(CacheFile(version: ChannelNamePrompt.version, entries: self.nameResults), to: Self.nameCacheURL)
            }
        }
    }

    private static func write<Entry: Codable>(_ file: CacheFile<Entry>, to url: URL?) {
        guard let url, let data = try? JSONEncoder().encode(file) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Keeps the newest 80% once `limit` is exceeded, so trimming is rare.
    private static func trimmed<Entry>(
        _ entries: [String: Entry],
        to limit: Int,
        savedAt: KeyPath<Entry, Date>
    ) -> [String: Entry] {
        guard entries.count > limit else { return entries }
        let keep = entries.sorted { $0.value[keyPath: savedAt] > $1.value[keyPath: savedAt] }.prefix(limit * 4 / 5)
        return Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    // MARK: - Keychain

    private static func readKey() -> String? {
        guard let data = KeychainHelper.read(service: Keys.keychainService, account: Keys.keychainAccount),
              let key = String(data: data, encoding: .utf8), !key.isEmpty
        else { return nil }
        return key
    }

    private static func hint(for key: String) -> String {
        String(key.suffix(4))
    }

    #if targetEnvironment(simulator)
    /// The tvOS Simulator can't paste into a text field (tvOS has no
    /// pasteboard), so `scripts/sim-openrouter-key.sh` relaunches the app with
    /// the key in `OPENROUTER_API_KEY`, which is stored here. Simulator builds
    /// only: on an Apple TV nothing outside the app sets its environment.
    private static func importLaunchKey(from environment: [String: String]) {
        guard let raw = environment[Keys.launchEnvironmentKey] else { return }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key != readKey() else { return }
        do {
            try KeychainHelper.save(Data(key.utf8), service: Keys.keychainService, account: Keys.keychainAccount)
            logger.info("Stored the OpenRouter key from the launch environment")
        } catch {
            logger.error("Couldn't store the OpenRouter key from the launch environment: \(error.localizedDescription, privacy: .public)")
        }
    }
    #endif
}
