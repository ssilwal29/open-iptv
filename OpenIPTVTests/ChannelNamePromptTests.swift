import CryptoKit
import Foundation
import Testing
@testable import OpenIPTV

@Suite("Channel name AI clean-up")
struct ChannelNamePromptTests {
    @Test func parsesWrappedFencedAndBareJSON() throws {
        let wrapped = #"{"names":[{"id":"0","name":"TF1","region":"FR","quality":"4K","tags":[],"detail":null,"offAir":false,"separator":false}]}"#
        #expect(try ChannelNamePrompt.parse(wrapped).first?.name == "TF1")

        let fenced = "Sure:\n```json\n" + wrapped + "\n```"
        #expect(try ChannelNamePrompt.parse(fenced).count == 1)

        // The no-schema retry may drop fields or send numeric ids.
        let bare = #"[{"id":3,"name":"France 4K","separator":true}]"#
        let item = try #require(try ChannelNamePrompt.parse(bare).first)
        #expect(item.id == "3")
        #expect(item.separator == true)
        #expect(item.quality == nil)
    }

    @Test func rejectsNonJSON() {
        #expect(throws: (any Error).self) { try ChannelNamePrompt.parse("I can't do that.") }
    }

    @Test func outputIsValidatedAndClamped() throws {
        let output = ChannelNamePrompt.OutputItem(
            id: "0",
            name: "  France 2  ",
            region: " fr ",
            quality: "fhd",
            tags: ["RAW", "raw", "FHD", "  ", "A very long tag", "+6h", "VIP"],
            detail: "null",
            offAir: nil,
            separator: false
        )
        let name = try #require(ChannelNamePrompt.formattedName(from: output, kind: .channel))
        #expect(name.name == "France 2")
        #expect(name.region == "FR")
        #expect(name.quality == "FHD")
        #expect(name.tags == ["RAW", "A very lon"], "deduped, quality dropped, clipped, at most two")
        #expect(name.detail == nil)
        #expect(!name.isOffAir)
        #expect(!name.isSeparator)
    }

    @Test func unknownQualityAndJunkRegionAreDropped() throws {
        let output = ChannelNamePrompt.OutputItem(id: "0", name: "Sky Sports", region: "|| ", quality: "UHD")
        let name = try #require(ChannelNamePrompt.formattedName(from: output, kind: .channel))
        #expect(name.quality == nil, "only the listed qualities are shown")
        #expect(name.region == nil)
    }

    @Test func blankNameFallsBackToRaw() {
        let blank = ChannelNamePrompt.OutputItem(id: "0", name: "   ")
        #expect(ChannelNamePrompt.formattedName(from: blank, kind: .channel) == nil)
        #expect(ChannelNamePrompt.formattedName(from: .init(id: "1", name: nil), kind: .category) == nil)
    }

    @Test func onlyChannelsCanBeSeparators() throws {
        let output = ChannelNamePrompt.OutputItem(id: "0", name: "France 4K", separator: true)
        #expect(try #require(ChannelNamePrompt.formattedName(from: output, kind: .channel)).isSeparator)
        #expect(try #require(ChannelNamePrompt.formattedName(from: output, kind: .category)).isSeparator == false)
    }

    /// "France 4K", "France HD" and "France VIP RAW" must not all collapse to
    /// "France": a group's quality and variant words stay in its name.
    @Test func categoriesAndSeparatorsKeepQualityInTheName() throws {
        let split = ChannelNamePrompt.OutputItem(id: "0", name: "France", region: "FR", quality: "4K", tags: ["VIP", "RAW"])
        let category = try #require(ChannelNamePrompt.formattedName(from: split, kind: .category))
        #expect(category.name == "France 4K VIP RAW")
        #expect(category.quality == nil)
        #expect(category.tags.isEmpty)
        #expect(category.region == "FR")

        let divider = ChannelNamePrompt.OutputItem(id: "1", name: "France 4K", quality: "4K", separator: true)
        let separator = try #require(ChannelNamePrompt.formattedName(from: divider, kind: .channel))
        #expect(separator.name == "France 4K", "not duplicated when already in the name")
        #expect(ChannelNamePrompt.display(for: separator).badges.isEmpty)

        // Channels keep quality as a badge.
        let channel = try #require(ChannelNamePrompt.formattedName(from: .init(id: "2", name: "TF1", quality: "4K"), kind: .channel))
        #expect(channel.name == "TF1")
        #expect(channel.quality == "4K")
    }

    @Test func appendsOnlyMissingWholeWords() {
        #expect(ChannelNamePrompt.appendingMissingWords(["HD"], to: "France HD") == "France HD")
        #expect(ChannelNamePrompt.appendingMissingWords(["hd"], to: "France HD") == "France HD")
        #expect(ChannelNamePrompt.appendingMissingWords(["HD"], to: "HDTV Channel") == "HDTV Channel HD")
        #expect(ChannelNamePrompt.appendingMissingWords(["24/7", "+6h"], to: "Crime 24/7") == "Crime 24/7 +6h")
    }

    @Test func displayPutsQualityBeforeTags() throws {
        let output = ChannelNamePrompt.OutputItem(
            id: "0", name: "Soccer PPV 109", region: "FR", quality: "HD", tags: ["PPV"], offAir: true
        )
        let display = ChannelNamePrompt.display(for: try #require(ChannelNamePrompt.formattedName(from: output, kind: .channel)))
        #expect(display.badges == ["HD", "PPV"])
        #expect(display.isOffAir)
        #expect(display.isFormatted)
        #expect(display.listLabel == "Soccer PPV 109", "cleaned names keep their casing")
    }

    @Test func rawDisplayKeepsTheProviderName() {
        let raw = NameDisplay.raw("FR| tf1 4K")
        #expect(raw.name == "FR| tf1 4K")
        #expect(raw.listLabel == "FR| TF1 4K", "raw names stay upper-cased in lists, as before")
        #expect(raw.badges.isEmpty)
        #expect(!raw.isFormatted)
    }

    @Test func cacheKeyDependsOnKindAndName() {
        let channel = ChannelNamePrompt.cacheKey(kind: .channel, name: "FR| TF1 4K")
        #expect(channel == ChannelNamePrompt.cacheKey(kind: .channel, name: "FR| TF1 4K"))
        #expect(channel != ChannelNamePrompt.cacheKey(kind: .category, name: "FR| TF1 4K"))
        #expect(channel != ChannelNamePrompt.cacheKey(kind: .channel, name: "FR| TF1 HD"))
        #expect(channel != EPGFormatterPrompt.cacheKey(title: "FR| TF1 4K", description: ""))
        #expect(channel.count == 64)
    }

    /// Guide entries cached before the key helper was shared still match.
    @Test func programmeCacheKeysAreUnchanged() {
        // The pre-refactor formula, verbatim.
        let input = "\(EPGFormatterPrompt.version)\u{1F}News\u{1F}x"
        let legacy = SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(EPGFormatterPrompt.cacheKey(title: "News", description: "x") == legacy)
    }

    @Test func userMessageCarriesOnlyTheName() throws {
        let message = ChannelNamePrompt.userMessage(for: [.init(id: "0", kind: .category, name: "FR| FRANCE 4K")])
        let json = try #require(message.split(separator: "\n", maxSplits: 1).last.map(String.init))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [[String: String]]])
        #expect(object["names"] == [["id": "0", "kind": "category", "name": "FR| FRANCE 4K"]])
    }

    /// The schema must serialise (it carries a JSON null in an enum) and
    /// require exactly the fields it declares, as strict mode demands.
    @Test func schemaIsStrictAndSerialisable() throws {
        let data = try JSONSerialization.data(withJSONObject: ChannelNamePrompt.schema)
        let schema = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let names = try #require((schema["properties"] as? [String: Any])?["names"] as? [String: Any])
        let item = try #require(names["items"] as? [String: Any])
        let required = Set(try #require(item["required"] as? [String]))
        let declared = Set(try #require(item["properties"] as? [String: Any]).keys)
        #expect(required == declared)
        #expect(item["additionalProperties"] as? Bool == false)
    }
}
