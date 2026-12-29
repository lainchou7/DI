import Combine
import Foundation

// MARK: - model

/// One sung piece of a line with its own timing, in seconds of the track: a syllable or
/// a word from a word-timed source, or an estimate when the source only times lines.
struct LyricWord: Equatable {
    var text: String
    var start: Double
    var end: Double
}

/// A line of the lyric sheet. `words` always spells `text`; for line-timed sources the
/// words are spread across the line by `LyricParser.estimateWords`, so every stage theme
/// can light the line piece by piece without asking where the timing came from.
struct LyricLine: Equatable, Identifiable {
    let id: Int
    var start: Double
    var end: Double
    var text: String
    var words: [LyricWord]
    var translation: String?

    /// Nothing to sing: a gap the source marks with an empty line or an ellipsis.
    var isInterlude: Bool {
        text.trimmingCharacters(in: .whitespaces).allSatisfy { ".…·。 ".contains($0) }
    }
}

/// The untouched lyric text a sheet was built from, so the Folia stage (D-086) can hand
/// the original payload to Folia's own parser instead of DI's. Nil for placeholder sheets.
struct RawLyricText: Equatable {
    /// NetEase payload: YRC word timing, plain LRC, translation. Any part may be nil.
    var yrc: String?
    var lrc: String?
    var tlyric: String?
    /// AMLL TTML DB 的逐字歌词原文（TTML XML），DI 不解析、页面端由 Folia 解析。
    var ttml: String?
    /// False for LRCLIB-style sources: `lrc` plus a translation LRC, no word timing.
    var fromNetease: Bool
}

struct Lyrics: Equatable {
    enum Source: String {
        case netease = "网易云音乐"
        case amll = "AMLL 歌词库"
        case lrclib = "LRCLIB"
        case placeholder = ""
    }

    var lines: [LyricLine]
    var source: Source
    /// True when the source timed every word, false when DI estimated them.
    var wordTimed: Bool
    /// What the sheet was parsed from, when it came from the network.
    var raw: RawLyricText?

    /// The line being sung at `time`: the last one that has started. Nil before the first.
    func lineIndex(at time: Double) -> Int? {
        var low = 0
        var high = lines.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].start <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }

    /// What the stage shows when no source has the song: its own name as the one line,
    /// lit over the first seconds so every theme still has something to perform.
    static func placeholder(title: String, artist: String) -> Lyrics {
        let text = title.isEmpty ? "DI" : title
        let words = LyricParser.estimateWords(for: text, start: 0.2, singing: 2.4)
        var line = LyricLine(
            id: 0, start: 0, end: .greatestFiniteMagnitude, text: text, words: words)
        line.translation = artist.isEmpty ? nil : artist
        return Lyrics(lines: [line], source: .placeholder, wordTimed: false)
    }
}

// MARK: - parsing

enum LyricParser {
    /// Plain LRC: `[mm:ss.xx]text`, a line may carry several stamps. Tags like `[ar:…]`
    /// and 网易云's JSON credit lines (`{"t":0,"c":[…]}`) are skipped.
    static func lrc(_ source: String) -> [(time: Double, text: String)] {
        var result: [(time: Double, text: String)] = []
        for raw in source.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[") else { continue }
            var rest = Substring(line)
            var stamps: [Double] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                guard let seconds = timestamp(tag) else { break }
                stamps.append(seconds)
                rest = rest[rest.index(after: close)...]
            }
            guard !stamps.isEmpty else { continue }
            let text = rest.trimmingCharacters(in: .whitespaces)
            for stamp in stamps { result.append((time: stamp, text: text)) }
        }
        return result.sorted { $0.time < $1.time }
    }

    /// `mm:ss`, `mm:ss.xx`, `mm:ss.xxx` or `mm:ss:xx`.
    private static func timestamp(_ tag: Substring) -> Double? {
        let parts = tag.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, let minutes = Double(parts[0]) else { return nil }
        if parts.count == 3 {
            guard let seconds = Double(parts[1]), let hundredths = Double(parts[2]) else {
                return nil
            }
            return minutes * 60 + seconds + hundredths / 100
        }
        guard let seconds = Double(parts[1]) else { return nil }
        return minutes * 60 + seconds
    }

    /// 网易云's word-timed format: `[lineStartMs,lineDurMs](wordStartMs,wordDurMs,0)word…`.
    static func yrc(_ source: String) -> [(start: Double, end: Double, words: [LyricWord])] {
        let marker = try? NSRegularExpression(pattern: #"\((\d+),(\d+),-?\d+\)"#)
        var result: [(start: Double, end: Double, words: [LyricWord])] = []
        for raw in source.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let head = line[line.index(after: line.startIndex)..<close]
                .split(separator: ",")
            guard head.count == 2, let startMs = Double(head[0]), let durMs = Double(head[1])
            else { continue }
            let body = String(line[line.index(after: close)...])
            let ns = body as NSString
            let matches = marker?.matches(
                in: body, range: NSRange(location: 0, length: ns.length)) ?? []
            var words: [LyricWord] = []
            for (index, match) in matches.enumerated() {
                let textStart = match.range.location + match.range.length
                let textEnd = index + 1 < matches.count
                    ? matches[index + 1].range.location : ns.length
                let text = ns.substring(with: NSRange(location: textStart, length: textEnd - textStart))
                guard !text.isEmpty,
                    let wordStart = Double(ns.substring(with: match.range(at: 1))),
                    let wordDur = Double(ns.substring(with: match.range(at: 2)))
                else { continue }
                words.append(LyricWord(
                    text: text, start: wordStart / 1000, end: (wordStart + wordDur) / 1000))
            }
            guard !words.isEmpty else { continue }
            result.append((start: startMs / 1000, end: (startMs + durMs) / 1000, words: words))
        }
        return result.sorted { $0.start < $1.start }
    }

    /// Pieces a line is lit in when nothing timed them: CJK one character at a time,
    /// anything else a word at a time with its trailing space kept.
    static func pieces(of text: String) -> [String] {
        var pieces: [String] = []
        var latin = ""
        for character in text {
            if character.isCJK {
                if !latin.isEmpty { pieces.append(latin); latin = "" }
                pieces.append(String(character))
            } else if character == " " {
                latin.append(character)
                pieces.append(latin)
                latin = ""
            } else {
                latin.append(character)
            }
        }
        if !latin.isEmpty { pieces.append(latin) }
        // A space on its own (two in a row, a leading one) rides the piece before it.
        var merged: [String] = []
        for piece in pieces {
            if piece.trimmingCharacters(in: .whitespaces).isEmpty, !merged.isEmpty {
                merged[merged.count - 1] += piece
            } else {
                merged.append(piece)
            }
        }
        return merged
    }

    /// Spreads a line's pieces over `singing` seconds, a CJK character counting as one
    /// beat and a Latin word as one per four letters.
    static func estimateWords(for text: String, start: Double, singing: Double) -> [LyricWord] {
        let parts = Self.pieces(of: text)
        guard !parts.isEmpty else { return [] }
        let weights = parts.map { piece -> Double in
            let letters = piece.trimmingCharacters(in: .whitespaces).count
            if piece.first?.isCJK == true { return 1 }
            return max(1, Double(letters) / 4)
        }
        let total = weights.reduce(0, +)
        var cursor = start
        return zip(parts, weights).map { piece, weight -> LyricWord in
            let length = singing * weight / total
            defer { cursor += length }
            return LyricWord(text: piece, start: cursor, end: cursor + length)
        }
    }

    /// Credit lines (作词 : …, Composer: …) that 网易云 puts at either end of a sheet.
    ///
    /// A colon near the start is not enough: "Baby: …" is a lyric. The words before the
    /// colon have to name a credit, or be set off the way 网易云 sets its credits, " : ".
    static func isCredit(_ text: String) -> Bool {
        guard let colon = text.firstIndex(where: { $0 == ":" || $0 == "：" }) else { return false }
        let head = text[..<colon].trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty, head.count <= 12,
            text.distance(from: text.startIndex, to: colon) <= 14
        else { return false }
        if text[colon...].hasPrefix(": "), text[..<colon].hasSuffix(" ") { return true }
        let lowered = head.lowercased()
        if creditHan.contains(where: { lowered.contains($0) }) { return true }
        let words = lowered.split(whereSeparator: { !$0.isLetter })
        return words.contains { word in
            creditWords.contains { word.hasPrefix($0) } || ["op", "sp", "isrc"].contains(String(word))
        }
    }

    private static let creditHan = [
        "作词", "作曲", "编曲", "制作", "监制", "混音", "母带", "录音", "和声", "和音", "吉他",
        "贝斯", "鼓", "弦乐", "钢琴", "键盘", "出品", "发行", "企划", "统筹", "词", "曲", "演唱",
        "原唱", "翻唱", "作詞", "編曲",
    ]
    private static let creditWords = [
        "lyric", "compos", "arrang", "produc", "written", "music", "mix", "master", "vocal",
        "guitar", "bass", "drum", "piano", "keyboard", "string", "record", "engineer",
    ]

    /// Builds the sheet from a main LRC, an optional word-timed YRC and an optional
    /// translation LRC. YRC wins whenever it has lines.
    static func sheet(
        lrc: String?, yrc: String?, translation: String?, source: Lyrics.Source
    ) -> Lyrics? {
        var lines: [LyricLine] = []
        var wordTimed = false
        if let yrc, case let timed = Self.yrc(yrc), !timed.isEmpty {
            wordTimed = true
            lines = timed.enumerated().map { index, entry -> LyricLine in
                LyricLine(
                    id: index, start: entry.start, end: entry.end,
                    text: entry.words.map(\.text).joined(), words: entry.words)
            }
        } else if let lrc {
            let stamped = Self.lrc(lrc)
            lines = stamped.enumerated().map { index, entry -> LyricLine in
                let next = index + 1 < stamped.count ? stamped[index + 1].time : entry.time + 6
                let gap = max(0.3, next - entry.time)
                // People rarely sing a line for its whole slot: a long slot is mostly the
                // band, so the words are paced at a singing rate and the rest held.
                let beats = Double(Self.pieces(of: entry.text).count)
                let singing = min(max(0.3, gap - 0.15), beats * 0.32 + 0.5)
                return LyricLine(
                    id: index, start: entry.time, end: entry.time + gap,
                    text: entry.text,
                    words: Self.estimateWords(for: entry.text, start: entry.time, singing: singing))
            }
        }

        // Credits at either end are not lyrics.
        while let first = lines.first, isCredit(first.text) || first.text.isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, isCredit(last.text) || last.text.isEmpty {
            lines.removeLast()
        }
        guard !lines.isEmpty, lines.contains(where: { !$0.isInterlude }) else { return nil }

        if let translation {
            let stamped = Self.lrc(translation).filter { !$0.text.isEmpty && !Self.isCredit($0.text) }
            for index in lines.indices {
                let start = lines[index].start
                if let match = stamped.min(by: { abs($0.time - start) < abs($1.time - start) }),
                    abs(match.time - start) < 0.6
                {
                    lines[index].translation = match.text
                }
            }
        }
        for index in lines.indices {
            lines[index] = LyricLine(
                id: index, start: lines[index].start, end: lines[index].end,
                text: lines[index].text, words: lines[index].words,
                translation: lines[index].translation)
        }
        let raw: RawLyricText?
        if source == .netease {
            // 原文转发给 Folia 的解析器（D-086）：它认网易云接口的原始形状。
            raw = (yrc != nil || lrc != nil)
                ? RawLyricText(yrc: yrc, lrc: lrc, tlyric: translation, ttml: nil, fromNetease: true)
                : nil
        } else if let lrc {
            raw = RawLyricText(yrc: nil, lrc: lrc, tlyric: translation, ttml: nil, fromNetease: false)
        } else {
            raw = nil
        }
        return Lyrics(lines: lines, source: source, wordTimed: wordTimed, raw: raw)
    }

    /// A sheet carrying nothing but a raw TTML document from the AMLL TTML DB: DI has no
    /// TTML parser, the Folia stage parses it in the page (`formatHint: 'ttml'`). The
    /// SwiftUI stage cannot draw it and shows the placeholder instead.
    static func ttmlSheet(_ ttml: String) -> Lyrics {
        Lyrics(
            lines: [], source: .amll, wordTimed: true,
            raw: RawLyricText(yrc: nil, lrc: nil, tlyric: nil, ttml: ttml, fromNetease: false))
    }
}

extension Character {
    /// Han, kana, Hangul and CJK punctuation: scripts set one character at a time.
    var isCJK: Bool {
        guard let scalar = unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x303F, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }
}

// MARK: - sources

/// Looks a song up by name. Only the stage asks, and only while it is open: the title and
/// artist go to 网易云音乐 first and LRCLIB second (D-086). Nothing else leaves the Mac.
enum LyricsFetcher {
    enum Outcome {
        case found(Lyrics)
        case instrumental
        case missing
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // 查词要快：慢端点宁可放弃走备胎，也不让整条链路拖上几十秒。
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 8
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    private static let browserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    static func fetch(title: String, artist: String, duration: Double) async -> Outcome {
        let startedAt = Date()
        let outcome = await race(title: title, artist: artist, duration: duration)
        NSLog("DI: lyrics fetch done in %.1fs (%@)", Date().timeIntervalSince(startedAt),
              String(describing: outcome).split(separator: "(").first.map(String.init) ?? "?")
        return outcome
    }

    /// 两路同时查、并行竞速，谁先出结果用谁。
    ///
    /// 这一层自己管住时长，不指望网络层守规矩：`group.next()` 会一直等某个分支，
    /// 那个分支要是卡住（连接挂着、半开的 TLS、限流后不回），整条查词就永远停在
    /// 「正在找歌词…」。所以每个源外面套一个硬超时壳，并且整轮再套一个总闸——
    /// 到了总闸就用手上已有的结果收尾，最坏情况是「没找到」，绝不是「卡住」。
    private static func race(title: String, artist: String, duration: Double) async -> Outcome {
        await withTaskGroup(of: (String, Outcome).self) { group in
            group.addTask {
                ("netease", await bounded(netease, title: title, artist: artist, duration: duration))
            }
            group.addTask {
                ("lrclib", await bounded(lrclib, title: title, artist: artist, duration: duration))
            }

            var neteaseOutcome: Outcome?
            var lrclibOutcome: Outcome?
            // 网易云有逐字（YRC），它先出结果就直接用；LRCLIB 先到时给网易云一点宽限
            // 交逐字版，赶不上就用 LRCLIB 的逐行版。
            var graceUntil: Date?

            while true {
                if let grace = graceUntil, Date() >= grace {
                    // 宽限结束，网易云没赶上：用 LRCLIB 已经到手的歌词。
                    if case .found(let sheet) = lrclibOutcome { return .found(sheet) }
                    if case .instrumental = lrclibOutcome { return .instrumental }
                    graceUntil = nil
                }
                guard let (source, outcome) = await group.next() else { break }
                switch source {
                case "netease":
                    neteaseOutcome = outcome
                    switch outcome {
                    case .found, .instrumental:
                        return outcome
                    case .missing:
                        break // 等 LRCLIB 收尾
                    }
                default: // "lrclib"
                    lrclibOutcome = outcome
                    switch outcome {
                    case .found:
                        if neteaseOutcome == nil {
                            graceUntil = Date().addingTimeInterval(1.2)
                        } else if case .found = neteaseOutcome {
                            return neteaseOutcome!
                        } else {
                            return outcome
                        }
                    case .instrumental:
                        if let neteaseOutcome {
                            if case .found = neteaseOutcome { return neteaseOutcome }
                            return outcome
                        }
                    case .missing:
                        if let neteaseOutcome {
                            if case .found = neteaseOutcome { return neteaseOutcome }
                            if case .instrumental = neteaseOutcome { return .instrumental }
                            return .missing
                        }
                    }
                }
            }

            // 一路被取消后的兜底汇总。
            if case .found(let sheet) = neteaseOutcome { return .found(sheet) }
            if case .instrumental = neteaseOutcome { return .instrumental }
            if case .found(let sheet) = lrclibOutcome { return .found(sheet) }
            if case .instrumental = lrclibOutcome { return .instrumental }
            return .missing
        }
    }

    /// 给一个源套上硬超时：到点就当它没查到，不让它拖住整轮。
    ///
    /// 取消不算失败：歌换掉了的时候旧请求被取消，那是正常的，直接把取消往上抛，
    /// 让调用方知道「这首歌的结果作废」而不是「这首歌没歌词」。
    private static func bounded(
        _ source: @escaping (String, String, Double) async -> Outcome,
        title: String, artist: String, duration: Double
    ) async -> Outcome {
        await withTaskGroup(of: Outcome.self) { group in
            group.addTask { await source(title, artist, duration) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(sourceTimeout * 1_000_000_000))
                return Outcome.missing
            }
            let first = await group.next() ?? .missing
            group.cancelAll()
            return first
        }
    }

    /// 一个源最多占多久。网易云要走搜索 + 歌词 + AMLL 交叉查，给它 5 秒；
    /// LRCLIB 一个请求就够，2.5 秒。
    private static let sourceTimeout: Double = 5

    // MARK: 网易云音乐

    private struct Candidate {
        let id: Int
        let name: String
        let artists: [String]
        let duration: Double
    }

    private static func netease(title: String, artist: String, duration: Double) async -> Outcome {
        let query = artist.isEmpty ? title : "\(title) \(artist)"
        // 两个搜索端点同时发：cloudsearch 对部分地区/网络会慢或被晾着，谁先给结果用谁。
        async let primary = neteaseSearch(
            "https://music.163.com/api/cloudsearch/pc", query: query)
        async let fallback = neteaseSearch(
            "https://music.163.com/api/search/get/web", query: query)
        var candidates = await primary
        if candidates.isEmpty {
            candidates = await fallback
        }
        guard let best = bestMatch(
            candidates, title: title, artist: artist, duration: duration)
        else { return .missing }

        // 两个歌词接口同时要：v1 带逐字（yv），旧接口兜底，谁先回用谁。
        // AMLL TTML DB 同一拍并行查（网易云的歌 ID 就是它的 ncmMusicId）。
        async let primaryLyric = neteaseJSON(
            "https://music.163.com/api/song/lyric/v1",
            items: [
                "id": String(best.id), "cp": "false", "lv": "0", "tv": "0", "rv": "0",
                "kv": "0", "yv": "0", "ytv": "0", "yrv": "0",
            ])
        async let legacyLyric = neteaseJSON(
            "https://music.163.com/api/song/lyric",
            items: ["id": String(best.id), "lv": "-1", "tv": "-1", "kv": "-1"])
        async let amllTtml = amllTtmlByNcmId(best.id)
        var json = await primaryLyric
        if lyricText(json?["lrc"]) == nil, lyricText(json?["yrc"]) == nil {
            json = await legacyLyric
        }
        guard let json else { return .missing }
        if json["pureMusic"] as? Bool == true || json["nolyric"] as? Bool == true {
            return .instrumental
        }

        // 逐字优先级：网易云 YRC → AMLL TTML → 网易云逐行 LRC。
        let yrcText = lyricText(json["yrc"])
        if let yrcText,
            let sheet = LyricParser.sheet(
                lrc: lyricText(json["lrc"]), yrc: yrcText,
                translation: lyricText(json["tlyric"]) ?? lyricText(json["ytlrc"]),
                source: .netease)
        {
            // 网易云 marks instrumentals with a single "纯音乐，请欣赏" line.
            if sheet.lines.count <= 2, sheet.lines.contains(where: { $0.text.contains("纯音乐") }) {
                return .instrumental
            }
            return .found(sheet)
        }
        // AMLL 的 TTML 逐字版：只在网易云没给逐字时才去问。AMLL 没收录这首歌会回
        // 404（约 1 秒多），收录了才有逐字。它有自己的硬超时，不许把整条链拖住。
        if yrcText == nil, let ttml = await amllTtml, !ttml.isEmpty {
            return .found(LyricParser.ttmlSheet(ttml))
        }
        if let sheet = LyricParser.sheet(
            lrc: lyricText(json["lrc"]), yrc: nil,
            translation: lyricText(json["tlyric"]) ?? lyricText(json["ytlrc"]),
            source: .netease)
        {
            if sheet.lines.count <= 2, sheet.lines.contains(where: { $0.text.contains("纯音乐") }) {
                return .instrumental
            }
            return .found(sheet)
        }
        return .missing
    }

    private static func lyricText(_ value: Any?) -> String? {
        guard let text = (value as? [String: Any])?["lyric"] as? String,
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    private static func neteaseSearch(_ endpoint: String, query: String) async -> [Candidate] {
        guard let json = await neteaseJSON(
            endpoint,
            items: ["s": query, "type": "1", "limit": "10", "offset": "0"]),
            let result = json["result"] as? [String: Any],
            let songs = result["songs"] as? [[String: Any]]
        else { return [] }
        return songs.compactMap { song in
            guard let id = song["id"] as? Int, let name = song["name"] as? String else {
                return nil
            }
            let people = (song["ar"] ?? song["artists"]) as? [[String: Any]] ?? []
            let milliseconds = (song["dt"] ?? song["duration"]) as? Double ?? 0
            return Candidate(
                id: id, name: name,
                artists: people.compactMap { $0["name"] as? String },
                duration: milliseconds / 1000)
        }
    }

    private static func neteaseJSON(_ endpoint: String, items: [String: String]) async -> [String: Any]? {
        guard var components = URLComponents(string: endpoint) else { return nil }
        components.queryItems = items.sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(browserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        guard let reply = try? await session.data(for: request),
            (reply.1 as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: reply.0)) as? [String: Any]
    }

    // MARK: AMLL TTML DB

    /// api.amll.dev 的应答统一包成 {status, data}；404 未收录、429 限流和其他非 200 都按
    /// nil 处理不重试（与 Folia 自己的客户端同一套礼节：带可识别的 UA，让上游好统计）。
    private static func amllJSON(path: String, query: [String: String]) async -> [String: Any]? {
        guard var components = URLComponents(string: "https://api.amll.dev" + path) else { return nil }
        components.queryItems = query.sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "0"
        request.setValue("DI/\(version) (https://di.lainchou.com)", forHTTPHeaderField: "User-Agent")
        guard let reply = try? await session.data(for: request),
            (reply.1 as? HTTPURLResponse)?.statusCode == 200,
            let body = (try? JSONSerialization.jsonObject(with: reply.0)) as? [String: Any],
            body["status"] as? Int == 200
        else { return nil }
        return body["data"] as? [String: Any]
    }

    /// 网易云的歌 ID 直接当 AMLL 的 ncmMusicId 查：一次请求换 TTML 逐字原文。
    ///
    /// 自己的硬超时：AMLL 没收录会回 404（实测 1.3 秒），但它偶尔会连着几十秒
    /// 不回。这条请求是在拿到网易云的逐行歌词之后才去问的，它要是卡住，整首歌的
    /// 歌词就跟着卡住——所以给它 2.5 秒，到点就当没有。
    private static func amllTtmlByNcmId(_ id: Int) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { await amllTtmlByNcmIdUnbounded(id) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func amllTtmlByNcmIdUnbounded(_ id: Int) async -> String? {
        guard let data = await amllJSON(path: "/v1/lyrics/get", query: ["ncmMusicId": String(id)]) else {
            return nil
        }
        if let format = data["format"] as? String, format != "ttml" { return nil }
        return data["lyrics"] as? String
    }

    // MARK: LRCLIB

    private static func lrclib(title: String, artist: String, duration: Double) async -> Outcome {
        guard var components = URLComponents(string: "https://lrclib.net/api/search") else {
            return .missing
        }
        components.queryItems = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "artist_name", value: artist))
        }
        guard let url = components.url else { return .missing }
        var request = URLRequest(url: url)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "0"
        request.setValue("DI/\(version) (https://di.lainchou.com)", forHTTPHeaderField: "User-Agent")
        guard let reply = try? await session.data(for: request),
            (reply.1 as? HTTPURLResponse)?.statusCode == 200,
            let entries = (try? JSONSerialization.jsonObject(with: reply.0)) as? [[String: Any]]
        else { return .missing }

        let candidates = entries.enumerated().map { index, entry -> Candidate in
            Candidate(
                id: index, name: entry["trackName"] as? String ?? "",
                artists: [entry["artistName"] as? String ?? ""],
                duration: entry["duration"] as? Double ?? 0)
        }
        let timed = candidates.filter {
            entries[$0.id]["syncedLyrics"] is String
                || entries[$0.id]["instrumental"] as? Bool == true
        }
        guard let best = bestMatch(timed, title: title, artist: artist, duration: duration) else {
            return .missing
        }
        let entry = entries[best.id]
        if entry["instrumental"] as? Bool == true { return .instrumental }
        guard let synced = entry["syncedLyrics"] as? String,
            let sheet = LyricParser.sheet(lrc: synced, yrc: nil, translation: nil, source: .lrclib)
        else { return .missing }
        return .found(sheet)
    }

    // MARK: matching

    /// The candidate most likely to be this recording, or nil when none is close enough
    /// that showing its words would beat showing none. A wrong sheet scrolling in time
    /// with the wrong song is worse than an honest "没有找到".
    ///
    /// 时长只是用来分辨同名同歌手的不同录音（现场版、伴奏版），它是加分项不是门槛：
    /// 播放器的时长不一定准（有的 App 报 0，有的报的是片段长度），差得远就当没有
    /// 这个信息，不该因此把明明对得上的歌判成没找到——那正是「查得到歌却没有歌词」。
    private static func bestMatch(
        _ candidates: [Candidate], title: String, artist: String, duration: Double
    ) -> Candidate? {
        let wantedTitle = normalized(title)
        let wantedArtist = normalized(artist)
        guard !wantedTitle.isEmpty else { return nil }

        var best: (Candidate, Int)?
        for candidate in candidates {
            let name = normalized(candidate.name)
            var score = 0
            if name == wantedTitle {
                score += 4
            } else if name.contains(wantedTitle) || wantedTitle.contains(name), !name.isEmpty {
                score += 2
            } else {
                continue
            }
            let artists = candidate.artists.map(normalized).filter { !$0.isEmpty }
            if !wantedArtist.isEmpty,
                artists.contains(where: { wantedArtist.contains($0) || $0.contains(wantedArtist) })
            {
                score += 3
            }
            if duration > 0, candidate.duration > 0 {
                let difference = abs(candidate.duration - duration)
                if difference <= 3 {
                    score += 3
                } else if difference <= 8 {
                    score += 1
                }
                // 差得远只是「多半是另一个录音」，不倒扣：播放器报的时长未必准。
            }
            if best == nil || score > best!.1 { best = (candidate, score) }
        }
        guard let best, best.1 >= 5 else { return nil }
        return best.0
    }

    /// Lower-cased, without spaces, punctuation or a trailing "(Live)"-style remark.
    private static func normalized(_ text: String) -> String {
        var value = text.lowercased()
        for (open, close) in [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")] {
            while let start = value.range(of: open), let end = value.range(
                of: close, range: start.upperBound..<value.endIndex)
            {
                // Keep a remark that IS the title ("(I Can't Get No) Satisfaction").
                guard value.distance(from: value.startIndex, to: start.lowerBound) > 0 else { break }
                value.removeSubrange(start.lowerBound..<end.upperBound)
            }
        }
        return String(value.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }.map(Character.init))
    }
}

// MARK: - store

/// The lyrics for whatever the stage is showing. Asked only by the stage, never by the
/// island: opening the stage is the user's consent to look a song up (D-086).
@MainActor
final class LyricsStore: ObservableObject {
    enum Phase: Equatable {
        case idle
        case searching
        case found(Lyrics)
        case instrumental
        case missing
    }

    @Published private(set) var phase: Phase = .idle
    /// The track `phase` belongs to.
    @Published private(set) var trackKey = ""

    private var cache: [String: (outcome: Phase, at: Date)] = [:]
    /// 抓词的那个任务。
    private var task: Task<Void, Never>?
    /// 总闸的那个任务：抓词自己出了问题时，由它来把「正在找」收掉。
    private var deadlineTask: Task<Void, Never>?

    /// A miss is asked again after this long, in case the network was down.
    private static let missRetry: TimeInterval = 10 * 60

    /// 查词最多花这么久。抓取链路自己也有闸，但这里再兜一层：到了点还没有结果，
    /// 就当这首歌没找到歌词。宁可显示「没找到」，也不要永远停在「正在找歌词…」——
    /// 那才是看着像坏了的样子。
    private static let fetchDeadline: TimeInterval = 12

    static func key(title: String, artist: String) -> String {
        "\(title)\u{1F}\(artist)"
    }

    func request(title: String, artist: String, duration: Double) {
        let key = Self.key(title: title, artist: artist)
        guard key != trackKey || phase == .idle else { return }
        task?.cancel()
        deadlineTask?.cancel()
        guard !title.isEmpty else {
            trackKey = key
            phase = .idle
            return
        }
        if let cached = cache[key], Self.isUsable(cached) {
            // 顺序要紧：先认下这首歌，再报结果。反过来的话，中间那一瞬
            // 「键已经是新歌、结果还是旧歌」，桥会把上一首的词推到新歌上。
            trackKey = key
            phase = cached.outcome
            return
        }
        trackKey = key
        phase = .searching
        task = Task { [weak self] in
            let outcome = await LyricsFetcher.fetch(title: title, artist: artist, duration: duration)
            guard !Task.isCancelled, let self, self.trackKey == key else { return }
            let phase: Phase
            switch outcome {
            case .found(let lyrics): phase = .found(lyrics)
            case .instrumental: phase = .instrumental
            case .missing: phase = .missing
            }
            self.cache[key] = (outcome: phase, at: Date())
            self.phase = phase
            let summary: String
            switch outcome {
            case .found(let lyrics):
                summary = "found (\(lyrics.source == .netease ? "netease" : "lrclib"), "
                    + "\(lyrics.lines.count) lines, word-timed: \(lyrics.wordTimed))"
            case .instrumental: summary = "instrumental"
            case .missing: summary = "missing"
            }
            NSLog("DI: lyrics %@", summary)
        }
        // 总闸：抓取链路自己也有超时，但万一它自己出了问题（取消抛错、某一步卡死），
        // 这里必须能把「正在找」这个状态收掉。抓词那个 Task 在被取消时会直接死掉，
        // 它自己的收尾代码不会跑——所以这个闸得由外面另开一个计时器来把。
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.fetchDeadline * 1_000_000_000))
            guard !Task.isCancelled, let self, self.trackKey == key, self.phase == .searching
            else { return }
            self.cache[key] = (outcome: .missing, at: Date())
            self.phase = .missing
            NSLog("DI: lyrics fetch timed out after %.0fs", Self.fetchDeadline)
        }
    }

    /// 缓存里这一条还能不能直接用。
    ///
    /// 「没找到」只缓存十分钟（网络可能是那会儿断的），其余结果一直有效。
    /// 注意这里曾经写成 `outcome != .missing || 时间没过` —— 那让「没找到」在十分钟内
    /// 一直有效，出了十分钟反而每次都重查，恰好把想要的重试逻辑反了。
    private static func isUsable(_ cached: (outcome: Phase, at: Date)) -> Bool {
        if case .missing = cached.outcome {
            return Date().timeIntervalSince(cached.at) < missRetry
        }
        return true
    }

    /// The stage closed: stop asking, keep what was found.
    func pause() {
        task?.cancel()
        task = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        if phase == .searching {
            phase = .idle
            trackKey = ""
        }
    }

    /// Development harness: a sheet supplied in place of the network.
    func inject(_ lyrics: Lyrics, title: String, artist: String) {
        task?.cancel()
        deadlineTask?.cancel()
        trackKey = Self.key(title: title, artist: artist)
        phase = .found(lyrics)
    }
}
