import Foundation

/// What a name belongs to; the prompt treats them slightly differently (only
/// channel entries can be section dividers).
enum NameKind: String, Codable, Sendable {
    case channel
    case category
}

/// A channel or category name after AI clean-up.
struct FormattedName: Codable, Hashable {
    let name: String
    /// Country/language code from the provider's prefix ("FR" for "FR| …").
    let region: String?
    /// One of `ChannelNamePrompt.qualities`.
    let quality: String?
    let tags: [String]
    /// Event line for pay-per-view / event feeds.
    let detail: String?
    /// An event feed with nothing on ("NO EVENT STREAMING NOW", "End | …").
    let isOffAir: Bool
    /// A divider row ("##### FRANCE 4K #####") rather than a real channel.
    let isSeparator: Bool
    var savedAt: Date = .now
}

/// What views render for a name: AI-formatted when available, raw otherwise.
struct NameDisplay: Equatable {
    /// The cleaned name, or the raw one when not formatted.
    let name: String
    let region: String?
    /// Quality first, then tags.
    let badges: [String]
    let detail: String?
    let isOffAir: Bool
    let isSeparator: Bool
    let isFormatted: Bool

    static func raw(_ name: String) -> NameDisplay {
        NameDisplay(name: name, region: nil, badges: [], detail: nil, isOffAir: false, isSeparator: false, isFormatted: false)
    }

    /// For lists that show raw provider names in capitals: a cleaned name
    /// keeps its natural casing, a raw one stays upper-cased as before.
    var listLabel: String { isFormatted ? name : name.uppercased() }
}

// MARK: - Prompt + parsing (pure, unit-tested)

enum ChannelNamePrompt {
    /// Bump when the prompt or schema changes so cached results are redone.
    static let version = "names-v1"

    static let qualities = ["8K", "4K", "FHD", "HD", "SD", "LQ"]

    static let system = """
    You clean up channel and category names from IPTV provider playlists so a TV app can \
    show them tidily. For every input item return one output with the same id. Each input \
    has a kind: "channel" (one live TV channel) or "category" (a group of channels).

    - name: the proper display name in natural casing, keeping brand styling (TF1, CNN, \
    BBC One, beIN Sports, Canal+, France 2). Remove country or language prefixes before a \
    separator ("FR|", "UK:", "AR -", "IN-PREM|"), decorative symbols (#, *, =, ★, repeated \
    - or |) and stray punctuation. For channels also remove quality and format markers \
    (8K, 4K, UHD, FHD, HD, SD, LQ, HEVC, H265, RAW, 60FPS, 2160P, 3840P, including \
    superscript forms such as ᴴᴰ ᴿᴬᵂ ⁶⁰ᶠᵖˢ ʰᵉᵛᶜ). For categories and separators keep \
    those words in the name, written plainly (ᴿᴬᵂ → RAW, ᴴᴰ → HD), because they tell \
    groups apart ("France 4K", "France VIP RAW"). Keep numbers and words that tell \
    channels apart (Sky Sports 2, France 3, +1, East Yorkshire, Wyoming). Keep the \
    original language and script — never translate or transliterate. Never invent a \
    different name; if unsure, keep the input wording with only casing and clutter fixed.
    - region: the country or language code from the name's prefix, upper case (FR, UK, \
    US, AR, ES), otherwise null. Never guess it from the rest of the name.
    - quality: channels only: 8K, 4K, FHD, HD, SD or LQ when the name states it (UHD, \
    2160P and 3840P mean 4K; 1080P means FHD), otherwise null. Ignore marketing such as \
    "8K EXCLUSIVE" in event feeds. Always null for categories and separators.
    - tags: channels only: zero to two short markers stated in the name that help choose \
    between streams, such as RAW, HEVC, 60 fps, VIP, PPV, 24/7, +6h, Backup. At most 10 \
    characters each. Never repeat the quality. Always empty for categories and separators.
    - detail: for event or pay-per-view feeds whose name carries an event, the event in \
    one short line ("Conaree FC vs Dieppe Bay Eagles · Premier League"), keeping any \
    date or time exactly as written; otherwise null.
    - offAir: true only when the name says the feed has no event on or has ended \
    ("NO EVENT STREAMING NOW", "End | …"), otherwise false.
    - separator: true only for a channel entry that is a divider labelling a group \
    rather than a real channel, such as "##### FRANCE 4K #####" or "----- SPORTS -----"; \
    its name is the group label. Always false for categories.
    """

    /// Strict JSON schema for structured output.
    static var schema: [String: Any] {
        let nullableString: [String: Any] = ["type": ["string", "null"]]
        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["names"],
            "properties": [
                "names": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["id", "name", "region", "quality", "tags", "detail", "offAir", "separator"],
                        "properties": [
                            "id": ["type": "string"],
                            "name": ["type": "string"],
                            "region": nullableString,
                            "quality": ["type": ["string", "null"], "enum": qualities.map { $0 as Any } + [NSNull()]],
                            "tags": ["type": "array", "items": ["type": "string"]],
                            "detail": nullableString,
                            "offAir": ["type": "boolean"],
                            "separator": ["type": "boolean"]
                        ]
                    ]
                ]
            ]
        ]
    }

    static let schemaName = "name_cleanup"

    struct InputItem: Encodable, Equatable {
        let id: String
        let kind: NameKind
        let name: String
    }

    struct OutputItem: Decodable, Equatable {
        let id: String
        let name: String?
        let region: String?
        let quality: String?
        let tags: [String]?
        let detail: String?
        let offAir: Bool?
        let separator: Bool?

        enum CodingKeys: String, CodingKey { case id, name, region, quality, tags, detail, offAir, separator }

        init(
            id: String, name: String?, region: String? = nil, quality: String? = nil, tags: [String]? = nil,
            detail: String? = nil, offAir: Bool? = nil, separator: Bool? = nil
        ) {
            self.id = id
            self.name = name
            self.region = region
            self.quality = quality
            self.tags = tags
            self.detail = detail
            self.offAir = offAir
            self.separator = separator
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.flexibleString(.id)
            name = try? c.decode(String.self, forKey: .name)
            region = try? c.decode(String.self, forKey: .region)
            quality = try? c.decode(String.self, forKey: .quality)
            tags = try? c.decode([String].self, forKey: .tags)
            detail = try? c.decode(String.self, forKey: .detail)
            offAir = try? c.decode(Bool.self, forKey: .offAir)
            separator = try? c.decode(Bool.self, forKey: .separator)
        }
    }

    static func userMessage(for items: [InputItem]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let json = (try? encoder.encode(["names": items])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "Clean up these names:\n\(json)"
    }

    /// Accepts `{"names":[…]}`, a bare array, or either wrapped in a Markdown
    /// code fence / surrounding prose.
    static func parse(_ content: String) throws -> [OutputItem] {
        let data = OpenRouterClient.jsonPayload(from: content)
        struct Wrapper: Decodable { let names: [OutputItem] }
        if let wrapped = try? JSONDecoder().decode(Wrapper.self, from: data) {
            return wrapped.names
        }
        do {
            return try JSONDecoder().decode([OutputItem].self, from: data)
        } catch {
            throw OpenRouterClient.ClientError.unreadable("expected a JSON list of names")
        }
    }

    /// Validates and clamps one model output. Nil when the name is unusable,
    /// so the raw name is shown instead.
    static func formattedName(from output: OutputItem, kind: NameKind) -> FormattedName? {
        func clean(_ value: String?, max: Int) -> String? {
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.lowercased() != "null" else { return nil }
            return String(trimmed.prefix(max))
        }
        guard let name = clean(output.name, max: 80) else { return nil }

        let region = clean(output.region, max: 8)?.uppercased()
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let quality = clean(output.quality, max: 4)?.uppercased()
        let validQuality = quality.flatMap { qualities.contains($0) ? $0 : nil }

        var seen = Set<String>()
        let tags = (output.tags ?? [])
            .compactMap { clean($0, max: 10) }
            .filter { tag in
                let folded = tag.lowercased()
                guard folded != validQuality?.lowercased(), !seen.contains(folded) else { return false }
                seen.insert(folded)
                return true
            }

        let isSeparator = kind == .channel && (output.separator ?? false)
        let keptTags = Array(tags.prefix(2))
        // A category's or divider's quality and variant words are what tell
        // groups apart ("France 4K" vs "France HD"), so they stay in the name,
        // never as badges. Fold back any the model split out anyway.
        if kind == .category || isSeparator {
            return FormattedName(
                name: String(appendingMissingWords([validQuality].compactMap { $0 } + keptTags, to: name).prefix(80)),
                region: (region?.isEmpty ?? true) ? nil : region,
                quality: nil,
                tags: [],
                detail: nil,
                isOffAir: false,
                isSeparator: isSeparator
            )
        }
        return FormattedName(
            name: name,
            region: (region?.isEmpty ?? true) ? nil : region,
            quality: validQuality,
            tags: keptTags,
            detail: clean(output.detail, max: 90),
            isOffAir: output.offAir ?? false,
            isSeparator: false
        )
    }

    /// `name` followed by each of `words` it doesn't already contain as a
    /// whole word (case-insensitive).
    static func appendingMissingWords(_ words: [String], to name: String) -> String {
        var result = name
        for word in words {
            let present = result
                .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+/")).inverted)
                .contains { $0.caseInsensitiveCompare(word) == .orderedSame }
            if !present { result += " \(word)" }
        }
        return result
    }

    static func display(for formatted: FormattedName) -> NameDisplay {
        NameDisplay(
            name: formatted.name,
            region: formatted.region,
            badges: [formatted.quality].compactMap { $0 } + formatted.tags,
            detail: formatted.detail,
            isOffAir: formatted.isOffAir,
            isSeparator: formatted.isSeparator,
            isFormatted: true
        )
    }

    /// Stable cache key for a raw name.
    static func cacheKey(kind: NameKind, name: String) -> String {
        AIFormatterCacheKey.make(version, kind.rawValue, name)
    }
}
