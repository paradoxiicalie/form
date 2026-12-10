import Foundation
import SQLite3

/// Offline + User Overlay SQLite FTS5 Food Database Engine for FORM v3.
/// Runs all SQLite3 operations serially on a dedicated background queue.
nonisolated final class FoodDatabaseManager: @unchecked Sendable {
    static let shared = FoodDatabaseManager()

    private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let dbQueue = DispatchQueue(label: "com.form.app.fooddb.serial", qos: .userInitiated)

    private var catalogDb: OpaquePointer?
    private var userDb: OpaquePointer?
    private var isInitialized = false

    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 8.0
        cfg.timeoutIntervalForResource = 8.0
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private static let brandAliases: [(String, String)] = [
        ("барни", "barni медвежонок"),
        ("barni", "барни медвежонок"),
        ("barilla", "барилла барила макароны паста"),
        ("барилла", "barilla барила"),
        ("барила", "barilla барилла"),
        ("bonduelle", "бондюэль бондюель"),
        ("бондюэль", "bonduelle бондюель"),
        ("бондюель", "bonduelle бондюэль"),
        ("korner", "корнер хлебцы доктор корнер"),
        ("корнер", "korner dr korner"),
        ("bombbar", "бомббар бомбар"),
        ("бомббар", "bombbar бомбар"),
        ("chikalab", "чикалаб"),
        ("чикалаб", "chikalab"),
        ("snaq", "снак фабрик snaqer"),
        ("exponenta", "экспонента"),
        ("экспонента", "exponenta"),
        ("epica", "эпика"),
        ("эпика", "epica"),
        ("teos", "теос"),
        ("теос", "teos"),
        ("пестравск", "pestravsky"),
        ("яшкино", "yashkino"),
        ("yashkino", "яшкино"),
        ("макфа", "makfa"),
        ("makfa", "макфа"),
        ("увелка", "uvelka"),
        ("uvelka", "увелка"),
        ("мистраль", "mistral"),
        ("mistral", "мистраль"),
        ("вкусвилл", "vkusvill"),
        ("vkusvill", "вкусвилл"),
        ("самокат", "samokat"),
        ("samokat", "самокат"),
        ("мираторг", "miratorg"),
        ("miratorg", "мираторг"),
        ("индилайт", "indilight"),
        ("indilight", "индилайт"),
        ("ростагрокомплекс", "александров"),
        ("александров", "ростагрокомплекс"),
        ("snickers", "сникерс"),
        ("сникерс", "snickers"),
        ("twix", "твикс"),
        ("твикс", "twix"),
        ("mars", "марс"),
        ("марс", "mars"),
        ("bounty", "баунти"),
        ("баунти", "bounty"),
        ("kitkat", "киткат"),
        ("киткат", "kitkat"),
        ("oreo", "орео"),
        ("орео", "oreo"),
        ("milka", "милка"),
        ("милка", "milka"),
        ("kinder", "киндер"),
        ("киндер", "kinder"),
        ("nutella", "нутелла нутела"),
        ("нутелла", "nutella"),
        ("нутела", "nutella нутелла"),
        ("ritter", "риттер"),
        ("риттер", "ritter"),
        ("hochland", "хохланд"),
        ("хохланд", "hochland"),
        ("almette", "альметте алметте"),
        ("альметте", "almette"),
        ("president", "президент"),
        ("президент", "president"),
        ("alpro", "алпро альпро"),
        ("алпро", "alpro"),
        ("nemoloko", "немолоко"),
        ("немолоко", "nemoloko"),
        ("ehrmann", "эрманн эрман"),
        ("эрман", "ehrmann"),
        ("lays", "лейс лэйс"),
        ("лейс", "lays"),
        ("pringles", "принглс"),
        ("принглс", "pringles"),
        ("heinz", "хайнц"),
        ("хайнц", "heinz"),
        ("jacobs", "якобс"),
        ("якобс", "jacobs"),
        ("rostic", "ростикс кфс kfc"),
        ("ростикс", "rostics kfc"),
        ("кфс", "rostics ростикс kfc"),
        ("kfc", "rostics ростикс кфс"),
        ("додо", "dodo"),
        ("dodo", "додо"),
        ("бургер кинг", "burger king"),
        ("burger king", "бургер кинг")
    ]

    private static let ruStopWords: Set<String> = [
        "с", "со", "в", "во", "и", "а", "на", "по", "из", "изо",
        "под", "над", "за", "ко", "к", "от", "до", "для", "о", "об", "при", "у"
    ]

    private static let ruSuffixes: [String] = [
        "ыми", "ими", "ого", "его", "ому", "ему", "ами", "ями",
        "ых", "их", "ую", "юю", "ая", "яя", "ое", "ее", "ые", "ие",
        "ым", "им", "ом", "ем", "ах", "ях", "ам", "ям", "ов", "ев",
        "ей", "ий", "ый", "ой", "а", "я", "у", "ю", "е", "о", "ы", "и", "ь"
    ]

    private init() {}

    deinit {
        if let db = catalogDb { sqlite3_close(db) }
        if let db = userDb { sqlite3_close(db) }
    }

    func warmUp() {
        dbQueue.async { [weak self] in
            self?.ensureDatabasesOpen()
        }
    }

    // MARK: - DB Initialization

    private func ensureDatabasesOpen() {
        if isInitialized { return }
        isInitialized = true

        // 1. Open bundled read-only catalog DB (ru_food_v3.sqlite)
        if let bundleURL = Bundle.main.url(forResource: "ru_food_v3", withExtension: "sqlite") {
            var db: OpaquePointer?
            let rc = sqlite3_open_v2(bundleURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
            if rc == SQLITE_OK, let opened = db {
                sqlite3_exec(opened, "PRAGMA query_only = ON;", nil, nil, nil)
                sqlite3_exec(opened, "PRAGMA cache_size = -4000;", nil, nil, nil)
                catalogDb = opened
            } else {
                if let db = db { sqlite3_close(db) }
                print("[FoodDB] Failed to open bundled ru_food_v3.sqlite: rc=\(rc)")
            }
        } else {
            print("[FoodDB] ru_food_v3.sqlite not found in Bundle.main")
        }

        // 2. Open read-write user DB (Documents/user_food_v3.sqlite)
        let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let userURL = docsURL.appendingPathComponent("user_food_v3.sqlite")
        var udb: OpaquePointer?
        let urc = sqlite3_open_v2(
            userURL.path,
            &udb,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX,
            nil
        )
        if urc == SQLITE_OK, let openedUser = udb {
            let schemaSQL = """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS user_products (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                norm_key TEXT NOT NULL UNIQUE,
                barcode TEXT,
                name TEXT NOT NULL,
                brand TEXT NOT NULL DEFAULT '',
                search_norm TEXT NOT NULL,
                cal100 REAL NOT NULL,
                p100 REAL NOT NULL,
                f100 REAL NOT NULL,
                c100 REAL NOT NULL,
                pack_weight_g REAL,
                piece_weight_g REAL,
                disabled_piece INTEGER NOT NULL DEFAULT 0,
                unit_label TEXT NOT NULL DEFAULT 'г',
                popularity INTEGER NOT NULL DEFAULT 5000,
                source TEXT NOT NULL DEFAULT 'Моя база',
                updated_at INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_user_products_barcode ON user_products(barcode) WHERE barcode IS NOT NULL AND barcode != '';
            CREATE VIRTUAL TABLE IF NOT EXISTS user_products_fts USING fts5(
                search_norm,
                brand,
                tokenize='unicode61 remove_diacritics 2',
                prefix='2 3 4'
            );
            """
            sqlite3_exec(openedUser, schemaSQL, nil, nil, nil)
            userDb = openedUser
        } else {
            if let udb = udb { sqlite3_close(udb) }
            print("[FoodDB] Failed to open user_food_v3.sqlite: rc=\(urc)")
        }
    }

    // MARK: - Normalization & Helpers

    private func normalizeText(_ raw: String) -> String {
        let lower = raw.lowercased().replacingOccurrences(of: "ё", with: "е")
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(lower.unicodeScalars.count)
        var lastWasSpace = true
        for sc in lower.unicodeScalars {
            let v = sc.value
            let isDigit = (v >= 0x30 && v <= 0x39)
            let isLatin = (v >= 0x61 && v <= 0x7A)
            let isCyr = (v >= 0x0430 && v <= 0x044F)
            if isDigit || isLatin || isCyr {
                scalars.append(sc)
                lastWasSpace = false
            } else if !lastWasSpace {
                scalars.append(" ")
                lastWasSpace = true
            }
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    private func collapseDoubles(_ text: String) -> String {
        guard text.count >= 3 else { return text }
        var out: [Character] = []
        out.reserveCapacity(text.count)
        var prev: Character?
        for ch in text {
            if ch != prev {
                out.append(ch)
                prev = ch
            }
        }
        return String(out)
    }

    private func translitLatToRu(_ text: String) -> String {
        var s = text.lowercased()
        let digraphs: [(String, String)] = [
            ("shch", "щ"), ("sch", "ш"), ("ch", "ч"), ("sh", "ш"), ("zh", "ж"),
            ("kh", "х"), ("ts", "ц"), ("ya", "я"), ("yu", "ю"), ("yo", "е"),
            ("ph", "ф"), ("th", "т"), ("ck", "к"), ("qu", "кв")
        ]
        for (src, dst) in digraphs {
            s = s.replacingOccurrences(of: src, with: dst)
        }
        let map: [Character: String] = [
            "a": "а", "b": "б", "c": "к", "d": "д", "e": "е", "f": "ф", "g": "г",
            "h": "х", "i": "и", "j": "дж", "k": "к", "l": "л", "m": "м", "n": "н",
            "o": "о", "p": "п", "q": "к", "r": "р", "s": "с", "t": "т", "u": "у",
            "v": "в", "w": "в", "x": "кс", "y": "и", "z": "з"
        ]
        var res = ""
        res.reserveCapacity(s.count)
        for ch in s {
            res += map[ch] ?? String(ch)
        }
        return res
    }

    private func translitRuToLat(_ text: String) -> String {
        let map: [Character: String] = [
            "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ж": "zh",
            "з": "z", "и": "i", "й": "y", "к": "k", "л": "l", "м": "m", "н": "n",
            "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u", "ф": "f",
            "х": "kh", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "shch", "ъ": "",
            "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya"
        ]
        var res = ""
        res.reserveCapacity(text.count)
        for ch in text.lowercased() {
            res += map[ch] ?? String(ch)
        }
        return res
    }

    private func stemRussianToken(_ word: String) -> String {
        guard word.count > 4 else { return word }
        for suf in Self.ruSuffixes {
            if word.hasSuffix(suf) {
                let cut = String(word.dropLast(suf.count))
                if cut.count >= 4 {
                    return collapseDoubles(cut)
                }
            }
        }
        return collapseDoubles(word)
    }

    private func culinaryRootPrefix(_ token: String) -> String? {
        if token.hasPrefix("греч") { return "греч" }
        if token.hasPrefix("молок") || token.hasPrefix("молоч") { return "молок" }
        if token.hasPrefix("куриц") || token.hasPrefix("курин") || token == "кура" { return "кур" }
        if token.hasPrefix("картош") || token.hasPrefix("картоф") { return "карто" }
        if token.hasPrefix("творог") || token.hasPrefix("творож") { return "творо" }
        if token.hasPrefix("говяд") || token.hasPrefix("говяж") { return "говя" }
        if token.hasPrefix("свин") { return "свин" }
        if token.hasPrefix("индейк") || token.hasPrefix("индюш") { return "инде" }
        if token.hasPrefix("овсян") { return "овсян" }
        if token.hasPrefix("сметан") { return "сметан" }
        if token.hasPrefix("макарон") { return "макарон" }
        if token.hasPrefix("яйц") || token.hasPrefix("яиц") || token.hasPrefix("яич") { return "яйц" }
        if token.hasPrefix("сырник") { return "сырник" }
        if token.hasPrefix("котлет") { return "котлет" }
        return nil
    }

    private func expandTokenVariants(_ rawToken: String) -> [String] {
        var set: [String] = []
        func add(_ s: String) {
            let clean = normalizeText(s)
            guard clean.count >= 2 else { return }
            for part in clean.split(separator: " ").map(String.init) where part.count >= 2 {
                if !set.contains(part) { set.append(part) }
            }
        }

        add(rawToken)
        let col = collapseDoubles(rawToken)
        if col.count >= 3 { add(col) }

        let stemmed = stemRussianToken(rawToken)
        if stemmed.count >= 4 { add(stemmed) }

        if let root = culinaryRootPrefix(rawToken), root.count >= 3 {
            add(root)
        }
        if rawToken.hasPrefix("яич") || rawToken.hasPrefix("яйц") || rawToken.hasPrefix("яиц") {
            add("яич")
            add("яйц")
        }

        let hasLat = rawToken.unicodeScalars.contains { $0.value >= 0x61 && $0.value <= 0x7A }
        let hasCyr = rawToken.unicodeScalars.contains { $0.value >= 0x0430 && $0.value <= 0x044F }
        if hasLat {
            let ru = translitLatToRu(rawToken)
            if ru.count >= 3 {
                add(ru)
                add(collapseDoubles(ru))
            }
        } else if hasCyr {
            let lat = translitRuToLat(rawToken)
            if lat.count >= 3 {
                add(lat)
                add(collapseDoubles(lat))
            }
        }

        for (needle, alias) in Self.brandAliases {
            if rawToken == needle || (rawToken.count >= 4 && needle.hasPrefix(rawToken)) {
                if let firstAliasWord = alias.split(separator: " ").first {
                    add(String(firstAliasWord))
                }
            }
        }
        return Array(set.prefix(6))
    }

    private func enrichSearchNorm(name: String, brand: String) -> String {
        let base = normalizeText("\(brand) \(name)")
        var extras: [String] = []
        for (needle, alias) in Self.brandAliases {
            if base.contains(needle) {
                extras.append(alias)
            }
        }
        for tok in base.split(separator: " ").map(String.init) where tok.count >= 3 {
            let col = collapseDoubles(tok)
            if col != tok && col.count >= 3 { extras.append(col) }
            let hasLat = tok.unicodeScalars.contains { $0.value >= 0x61 && $0.value <= 0x7A }
            let hasCyr = tok.unicodeScalars.contains { $0.value >= 0x0430 && $0.value <= 0x044F }
            if hasLat {
                let ru = translitLatToRu(tok)
                if ru.count >= 3 {
                    extras.append(ru)
                    extras.append(collapseDoubles(ru))
                }
            } else if hasCyr && !brand.isEmpty && normalizeText(brand).contains(tok) {
                let lat = translitRuToLat(tok)
                if lat.count >= 3 {
                    extras.append(lat)
                }
            }
        }
        if !extras.isEmpty {
            let allWords = (base + " " + normalizeText(extras.joined(separator: " "))).split(separator: " ").map(String.init)
            var seen = Set<String>()
            var unique: [String] = []
            for w in allWords where !w.isEmpty && !seen.contains(w) {
                seen.insert(w)
                unique.append(w)
            }
            return unique.joined(separator: " ")
        }
        return base
    }

    private func cleanBarcode(_ raw: String?) -> String? {
        guard let raw = raw else { return nil }
        let digits = raw.filter { $0.isNumber }
        guard digits.count >= 8 && digits.count <= 14 else { return nil }
        return digits
    }

    private func round1(_ v: Double) -> Double {
        (v * 10.0).rounded() / 10.0
    }

    private func doubleOrNil(_ stmt: OpaquePointer?, col: Int32) -> Double? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else { return nil }
        let v = sqlite3_column_double(stmt, col)
        return (v.isFinite && v > 0) ? v : nil
    }

    private func stringCol(_ stmt: OpaquePointer?, col: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, col) else { return "" }
        return String(cString: cstr)
    }

    private func stringOrNil(_ stmt: OpaquePointer?, col: Int32) -> String? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL,
              let cstr = sqlite3_column_text(stmt, col) else { return nil }
        let s = String(cString: cstr).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String?) {
        if let value = value, !value.isEmpty {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer?, index: Int32, value: Double?) {
        if let v = value, v.isFinite && v > 0 {
            sqlite3_bind_double(stmt, index, v)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    // MARK: - Search

    func search(query: String, limit: Int = 25, completion: @escaping @Sendable ([[String: Any]], Double) -> Void) {
        let clampedLimit = max(1, min(limit, 25))
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion([], 0.0)
            return
        }

        dbQueue.async { [weak self] in
            guard let self = self else {
                completion([], 0.0)
                return
            }
            let t0 = CFAbsoluteTimeGetCurrent()
            self.ensureDatabasesOpen()

            let normQuery = self.normalizeText(trimmed)
            let rawTokens = normQuery.split(separator: " ").map(String.init).filter { !$0.isEmpty }
            if rawTokens.isEmpty {
                completion([], 0.0)
                return
            }
            let filteredTokens = rawTokens.filter { !Self.ruStopWords.contains($0) }
            let tokens = filteredTokens.isEmpty ? rawTokens : filteredTokens
            let tokenVariantGroups: [[String]] = tokens.map { self.expandTokenVariants($0) }

            let queryBrandCandidates: [String] = {
                var arr: [String] = [normQuery, self.collapseDoubles(normQuery)]
                let ruQ = self.normalizeText(self.translitLatToRu(normQuery))
                let latQ = self.normalizeText(self.translitRuToLat(normQuery))
                if !ruQ.isEmpty { arr.append(ruQ); arr.append(self.collapseDoubles(ruQ)) }
                if !latQ.isEmpty { arr.append(latQ); arr.append(self.collapseDoubles(latQ)) }
                for (needle, alias) in Self.brandAliases where normQuery == needle || (normQuery.count >= 4 && needle.hasPrefix(normQuery)) {
                    if let first = alias.split(separator: " ").first {
                        arr.append(String(first))
                    }
                }
                return Array(Set(arr.filter { $0.count >= 3 }))
            }()

            let digitsOnly = trimmed.filter { $0.isNumber }
            let isBarcodeLike = digitsOnly.count >= 6 && digitsOnly.count <= 14 && digitsOnly.count == trimmed.replacingOccurrences(of: " ", with: "").count

            struct RankedCandidate {
                var dict: [String: Any]
                var score: Double
                var normKey: String
                var barcode: String?
            }

            var candidates: [RankedCandidate] = []

            func rankScore(name: String, brand: String, popularity: Int, bm25Score: Double, isUserDb: Bool, source: String) -> Double {
                let normName = self.normalizeText(name)
                let normBrand = self.normalizeText(brand)
                let normBrandCollapsed = self.collapseDoubles(normBrand)
                let normFull = self.normalizeText("\(brand) \(name)")
                var score = Double(popularity)
                if isUserDb { score += 100_000.0 }
                if source == "База РФ" || source == "Бренд РФ" || source == "Кулинария РФ" || source == "Сеть РФ" || source == "Локальная база" {
                    score += 3_000.0
                }
                if normName == normQuery || normFull == normQuery { score += 20_000.0 }
                else if normName.hasPrefix(normQuery) || normFull.hasPrefix(normQuery) { score += 8_000.0 }

                // Brand-search boost ("барилла" / "barilla" / "бондюэль" / "пестравский")
                if !normBrand.isEmpty && tokens.count <= 2 {
                    let isExactBrand = queryBrandCandidates.contains { cand in
                        normBrand == cand || normBrandCollapsed == cand || normBrand.hasPrefix(cand)
                    }
                    if isExactBrand {
                        score += 22_000.0
                    }
                }

                if tokens.count == 1, let firstWord = normName.split(separator: " ").first {
                    let fw = String(firstWord)
                    if fw == tokens[0] || tokenVariantGroups[0].contains(where: { $0.count >= 4 && fw.hasPrefix($0) }) {
                        score += 5_500.0
                    }
                }

                let matchedGroupsName = tokenVariantGroups.reduce(0) { acc, grp in
                    acc + (grp.contains { v in normName.contains(v) } ? 1 : 0)
                }
                let matchedGroupsFull = tokenVariantGroups.reduce(0) { acc, grp in
                    acc + (grp.contains { v in normFull.contains(v) } ? 1 : 0)
                }
                score += Double(matchedGroupsFull) * 4_500.0
                score += Double(matchedGroupsName) * 2_000.0
                if matchedGroupsName == tokenVariantGroups.count {
                    score += 6_000.0
                } else if matchedGroupsFull == tokenVariantGroups.count {
                    score += 3_000.0
                }

                score -= bm25Score * 120.0
                return score
            }

            // Helper to run read query on userDb or catalogDb
            func queryUserDb(ftsQuery: String?, likePattern: String?, barcodeDigits: String?, fetchLimit: Int) {
                guard let udb = self.userDb else { return }
                let sql: String
                if let _ = barcodeDigits {
                    sql = """
                    SELECT barcode, name, brand, cal100, p100, f100, c100, pack_weight_g, piece_weight_g, disabled_piece, unit_label, popularity, source, 0.0
                    FROM user_products
                    WHERE barcode LIKE ?
                    ORDER BY popularity DESC, updated_at DESC
                    LIMIT ?
                    """
                } else if let _ = ftsQuery {
                    sql = """
                    SELECT u.barcode, u.name, u.brand, u.cal100, u.p100, u.f100, u.c100, u.pack_weight_g, u.piece_weight_g, u.disabled_piece, u.unit_label, u.popularity, u.source, bm25(user_products_fts, 10.0, 5.0)
                    FROM user_products_fts f
                    JOIN user_products u ON u.id = f.rowid
                    WHERE user_products_fts MATCH ?
                    ORDER BY u.popularity DESC
                    LIMIT ?
                    """
                } else {
                    sql = """
                    SELECT barcode, name, brand, cal100, p100, f100, c100, pack_weight_g, piece_weight_g, disabled_piece, unit_label, popularity, source, 1.0
                    FROM user_products
                    WHERE search_norm LIKE ?
                    ORDER BY popularity DESC, updated_at DESC
                    LIMIT ?
                    """
                }

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(udb, sql, -1, &stmt, nil) == SQLITE_OK else { return }
                defer { sqlite3_finalize(stmt) }

                if let bc = barcodeDigits {
                    self.bindText(stmt, index: 1, value: "\(bc)%")
                } else if let fq = ftsQuery {
                    self.bindText(stmt, index: 1, value: fq)
                } else if let lp = likePattern {
                    self.bindText(stmt, index: 1, value: lp)
                }
                sqlite3_bind_int(stmt, 2, Int32(fetchLimit))

                while sqlite3_step(stmt) == SQLITE_ROW {
                    let bc = self.stringOrNil(stmt, col: 0)
                    let name = self.stringCol(stmt, col: 1)
                    let brand = self.stringCol(stmt, col: 2)
                    let cal100 = sqlite3_column_double(stmt, 3)
                    let p100 = self.round1(sqlite3_column_double(stmt, 4))
                    let f100 = self.round1(sqlite3_column_double(stmt, 5))
                    let c100 = self.round1(sqlite3_column_double(stmt, 6))
                    let packW = self.doubleOrNil(stmt, col: 7)
                    let pieceW = self.doubleOrNil(stmt, col: 8)
                    let disabledPiece = sqlite3_column_int(stmt, 9) != 0
                    let unitLabel = self.stringCol(stmt, col: 10)
                    let pop = Int(sqlite3_column_int(stmt, 11))
                    let src = self.stringCol(stmt, col: 12)
                    let bm = sqlite3_column_double(stmt, 13)

                    var dict: [String: Any] = [
                        "name": name,
                        "brand": brand,
                        "cal100": Int(cal100.rounded()),
                        "p100": p100,
                        "f100": f100,
                        "c100": c100,
                        "disabledPiece": disabledPiece,
                        "unitLabel": unitLabel.isEmpty ? "г" : unitLabel,
                        "source": src.isEmpty ? "Моя база" : src,
                        "isUserDb": true
                    ]
                    if let bc = bc { dict["barcode"] = bc }
                    if let pw = packW { dict["packWeightG"] = pw }
                    if let piw = pieceW, !disabledPiece { dict["pieceWeightG"] = piw }

                    let sc = rankScore(name: name, brand: brand, popularity: pop, bm25Score: bm, isUserDb: true, source: src)
                    let nKey = self.normalizeText("\(brand) \(name)")
                    candidates.append(RankedCandidate(dict: dict, score: sc, normKey: nKey, barcode: bc))
                }
            }

            func queryCatalogDb(ftsQuery: String?, likePattern: String?, barcodeDigits: String?, fetchLimit: Int) {
                guard let cdb = self.catalogDb else { return }
                let sql: String
                if let _ = barcodeDigits {
                    sql = """
                    SELECT barcode, name, brand, cal100, p100, f100, c100, pack_weight_g, piece_weight_g, unit_label, popularity, source, 0.0
                    FROM products
                    WHERE barcode LIKE ?
                    ORDER BY popularity DESC
                    LIMIT ?
                    """
                } else if let _ = ftsQuery {
                    sql = """
                    SELECT p.barcode, p.name, p.brand, p.cal100, p.p100, p.f100, p.c100, p.pack_weight_g, p.piece_weight_g, p.unit_label, p.popularity, p.source, bm25(products_fts, 10.0, 5.0)
                    FROM products_fts f
                    JOIN products p ON p.id = f.rowid
                    WHERE products_fts MATCH ?
                    ORDER BY p.popularity DESC, bm25(products_fts, 10.0, 5.0) ASC
                    LIMIT ?
                    """
                } else {
                    sql = """
                    SELECT barcode, name, brand, cal100, p100, f100, c100, pack_weight_g, piece_weight_g, unit_label, popularity, source, 1.5
                    FROM products
                    WHERE search_norm LIKE ?
                    ORDER BY popularity DESC
                    LIMIT ?
                    """
                }

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(cdb, sql, -1, &stmt, nil) == SQLITE_OK else { return }
                defer { sqlite3_finalize(stmt) }

                if let bc = barcodeDigits {
                    self.bindText(stmt, index: 1, value: "\(bc)%")
                } else if let fq = ftsQuery {
                    self.bindText(stmt, index: 1, value: fq)
                } else if let lp = likePattern {
                    self.bindText(stmt, index: 1, value: lp)
                }
                sqlite3_bind_int(stmt, 2, Int32(fetchLimit))

                while sqlite3_step(stmt) == SQLITE_ROW {
                    let bc = self.stringOrNil(stmt, col: 0)
                    let name = self.stringCol(stmt, col: 1)
                    let brand = self.stringCol(stmt, col: 2)
                    let cal100 = sqlite3_column_double(stmt, 3)
                    let p100 = self.round1(sqlite3_column_double(stmt, 4))
                    let f100 = self.round1(sqlite3_column_double(stmt, 5))
                    let c100 = self.round1(sqlite3_column_double(stmt, 6))
                    let packW = self.doubleOrNil(stmt, col: 7)
                    let pieceW = self.doubleOrNil(stmt, col: 8)
                    let unitLabel = self.stringCol(stmt, col: 9)
                    let pop = Int(sqlite3_column_int(stmt, 10))
                    let src = self.stringCol(stmt, col: 11)
                    let bm = sqlite3_column_double(stmt, 12)

                    var dict: [String: Any] = [
                        "name": name,
                        "brand": brand,
                        "cal100": Int(cal100.rounded()),
                        "p100": p100,
                        "f100": f100,
                        "c100": c100,
                        "disabledPiece": false,
                        "unitLabel": unitLabel.isEmpty ? "г" : unitLabel,
                        "source": src.isEmpty ? "База РФ" : src,
                        "isUserDb": false
                    ]
                    if let bc = bc { dict["barcode"] = bc }
                    if let pw = packW { dict["packWeightG"] = pw }
                    if let piw = pieceW { dict["pieceWeightG"] = piw }

                    let sc = rankScore(name: name, brand: brand, popularity: pop, bm25Score: bm, isUserDb: false, source: src)
                    let nKey = self.normalizeText("\(brand) \(name)")
                    candidates.append(RankedCandidate(dict: dict, score: sc, normKey: nKey, barcode: bc))
                }
            }

            if isBarcodeLike {
                queryUserDb(ftsQuery: nil, likePattern: nil, barcodeDigits: digitsOnly, fetchLimit: clampedLimit)
                queryCatalogDb(ftsQuery: nil, likePattern: nil, barcodeDigits: digitsOnly, fetchLimit: clampedLimit)
            } else {
                let ftsClauses: [String] = tokenVariantGroups.compactMap { grp in
                    let cleanTerms = grp.filter { !$0.isEmpty }
                    guard !cleanTerms.isEmpty else { return nil }
                    if cleanTerms.count == 1 {
                        return "\"\(cleanTerms[0])\"*"
                    }
                    return "(" + cleanTerms.map { "\"\($0)\"*" }.joined(separator: " OR ") + ")"
                }
                let ftsExpr = ftsClauses.joined(separator: " AND ")
                if !ftsExpr.isEmpty {
                    queryUserDb(ftsQuery: ftsExpr, likePattern: nil, barcodeDigits: nil, fetchLimit: 40)
                    queryCatalogDb(ftsQuery: ftsExpr, likePattern: nil, barcodeDigits: nil, fetchLimit: 100)
                }

                // Fallback to LIKE for short / infix queries or 1-char prefixes
                if candidates.count < clampedLimit {
                    let stemTokens = tokens.map { tok -> String in
                        let st = self.stemRussianToken(tok)
                        return st.count >= 4 ? st : tok
                    }
                    let likeExpr = "%" + stemTokens.joined(separator: "%") + "%"
                    queryUserDb(ftsQuery: nil, likePattern: likeExpr, barcodeDigits: nil, fetchLimit: 25)
                    queryCatalogDb(ftsQuery: nil, likePattern: likeExpr, barcodeDigits: nil, fetchLimit: 40)
                }

                // Pass 2: Relaxed OR FTS5 fallback for multi-word queries when strict AND yields few hits
                if candidates.count < 6 && ftsClauses.count >= 2 {
                    let relaxedExpr = ftsClauses.joined(separator: " OR ")
                    queryUserDb(ftsQuery: relaxedExpr, likePattern: nil, barcodeDigits: nil, fetchLimit: 30)
                    queryCatalogDb(ftsQuery: relaxedExpr, likePattern: nil, barcodeDigits: nil, fetchLimit: 100)
                }

                // Pass 3: Single-word typo/prefix fallback (e.g. "джинн" -> "джи", "макароны" -> "макаро")
                if candidates.isEmpty, let firstTok = tokens.first, tokens.count == 1, firstTok.count >= 5 {
                    let shortPrefix = String(firstTok.prefix(firstTok.count - 2))
                    if shortPrefix.count >= 3 {
                        let fuzzyFts = "\"\(shortPrefix)\"*"
                        queryUserDb(ftsQuery: fuzzyFts, likePattern: nil, barcodeDigits: nil, fetchLimit: 20)
                        queryCatalogDb(ftsQuery: fuzzyFts, likePattern: nil, barcodeDigits: nil, fetchLimit: 40)
                    }
                }
            }

            candidates.sort { $0.score > $1.score }
            var deduped: [[String: Any]] = []
            deduped.reserveCapacity(clampedLimit)
            var seenNames = Set<String>()
            var seenBarcodes = Set<String>()

            for c in candidates {
                if let bc = c.barcode, seenBarcodes.contains(bc) { continue }
                if !c.normKey.isEmpty && seenNames.contains(c.normKey) { continue }
                if let bc = c.barcode { seenBarcodes.insert(bc) }
                if !c.normKey.isEmpty { seenNames.insert(c.normKey) }
                deduped.append(c.dict)
                if deduped.count >= clampedLimit { break }
            }

            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            completion(deduped, (elapsedMs * 100.0).rounded() / 100.0)
        }
    }

    // MARK: - Barcode Lookup (User DB -> Offline Catalog -> Direct OFF v2 API)

    func lookupBarcode(_ rawBarcode: String, completion: @escaping @Sendable ([String: Any]?) -> Void) {
        guard let cleanCode = cleanBarcode(rawBarcode) else {
            completion(nil)
            return
        }

        dbQueue.async { [weak self] in
            guard let self = self else {
                completion(nil)
                return
            }
            self.ensureDatabasesOpen()

            if let userHit = self.queryUserByBarcode(cleanCode) {
                completion(userHit)
                return
            }
            if let catHit = self.queryCatalogByBarcode(cleanCode) {
                completion(catHit)
                return
            }

            // Online direct multi-source fallback (world OFF v2 -> ru OFF v0 -> barcode-list.ru)
            self.fetchBarcodeOnlineCascade(cleanCode) { [weak self] fetched in
                guard let self = self else {
                    completion(fetched)
                    return
                }
                if let item = fetched, (item["hasEmptyMacros"] as? Bool) != true {
                    self.upsertUserProduct(item) { _ in
                        completion(item)
                    }
                } else {
                    completion(fetched)
                }
            }
        }
    }

    private func queryUserByBarcode(_ code: String) -> [String: Any]? {
        guard let udb = userDb else { return nil }
        let sql = """
        SELECT barcode, name, brand, cal100, p100, f100, c100, pack_weight_g, piece_weight_g, disabled_piece, unit_label, source
        FROM user_products
        WHERE barcode = ?
        LIMIT 1
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(udb, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: code)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let name = stringCol(stmt, col: 1)
        let brand = stringCol(stmt, col: 2)
        let cal100 = sqlite3_column_double(stmt, 3)
        let p100 = round1(sqlite3_column_double(stmt, 4))
        let f100 = round1(sqlite3_column_double(stmt, 5))
        let c100 = round1(sqlite3_column_double(stmt, 6))
        let packW = doubleOrNil(stmt, col: 7)
        let pieceW = doubleOrNil(stmt, col: 8)
        let disabledPiece = sqlite3_column_int(stmt, 9) != 0
        let unitLabel = stringCol(stmt, col: 10)
        let src = stringCol(stmt, col: 11)

        var dict: [String: Any] = [
            "barcode": code,
            "name": name,
            "brand": brand,
            "cal100": Int(cal100.rounded()),
            "p100": p100,
            "f100": f100,
            "c100": c100,
            "disabledPiece": disabledPiece,
            "unitLabel": unitLabel.isEmpty ? "г" : unitLabel,
            "source": src.isEmpty ? "Моя база" : src,
            "isUserDb": true
        ]
        if let pw = packW { dict["packWeightG"] = pw }
        if let piw = pieceW, !disabledPiece { dict["pieceWeightG"] = piw }
        return dict
    }

    private func queryCatalogByBarcode(_ code: String) -> [String: Any]? {
        guard let cdb = catalogDb else { return nil }
        let sql = """
        SELECT barcode, name, brand, cal100, p100, f100, c100, pack_weight_g, piece_weight_g, unit_label, source
        FROM products
        WHERE barcode = ?
        LIMIT 1
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(cdb, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: code)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let name = stringCol(stmt, col: 1)
        let brand = stringCol(stmt, col: 2)
        let cal100 = sqlite3_column_double(stmt, 3)
        let p100 = round1(sqlite3_column_double(stmt, 4))
        let f100 = round1(sqlite3_column_double(stmt, 5))
        let c100 = round1(sqlite3_column_double(stmt, 6))
        let packW = doubleOrNil(stmt, col: 7)
        let pieceW = doubleOrNil(stmt, col: 8)
        let unitLabel = stringCol(stmt, col: 10)
        let src = stringCol(stmt, col: 11)

        var dict: [String: Any] = [
            "barcode": code,
            "name": name,
            "brand": brand,
            "cal100": Int(cal100.rounded()),
            "p100": p100,
            "f100": f100,
            "c100": c100,
            "disabledPiece": false,
            "unitLabel": unitLabel.isEmpty ? "г" : unitLabel,
            "source": src.isEmpty ? "База РФ" : src,
            "isUserDb": false
        ]
        if let pw = packW { dict["packWeightG"] = pw }
        if let piw = pieceW { dict["pieceWeightG"] = piw }
        return dict
    }

    private func parseGramsFromWeightString(_ raw: String?) -> Double? {
        guard let raw = raw, !raw.isEmpty else { return nil }
        let pattern = #"(\d+(?:[.,]\d+)?)\s*(кг|kg|мл|ml|г|g|л|l)(?=$|[^a-zA-Zа-яА-ЯёЁ])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              let rNum = Range(match.range(at: 1), in: raw),
              let rUnit = Range(match.range(at: 2), in: raw) else {
            return nil
        }
        let numStr = String(raw[rNum]).replacingOccurrences(of: ",", with: ".")
        guard var val = Double(numStr), val > 0 else { return nil }
        let unit = String(raw[rUnit]).lowercased()
        if unit == "кг" || unit == "kg" || unit == "л" || unit == "l" {
            val *= 1000.0
        }
        let rounded = val.rounded()
        return (rounded >= 5.0 && rounded <= 5000.0) ? rounded : nil
    }

    private func parsePieceWeightFromOFF(name: String, brand: String, servingSize: String?, packWeightG: Double?) -> Double? {
        let combined = "\(brand) \(name)".lowercased()
        let isBulkPattern = #"(хлебц|печень|крекер|сушк|пряник|круп|гречк|рис|овсян|макарон|хлопь|молок|кефир|йогурт|сметан|творог|сыр\b|масло|паста|соус|чипс|орех|пачк|упаковк|коробк)"#
        let isBulk = combined.range(of: isBulkPattern, options: .regularExpression) != nil

        if let srv = servingSize, !srv.isEmpty {
            let pat = #"(?:1\s*(?:шт|штук|пирожное|бисквит|печенье|хлебец|батончик|сырок|конфета|яйцо|piece|bar)[^0-9]{0,12})(\d+(?:[.,]\d+)?)\s*(?:г|g)\b"#
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: srv, range: NSRange(srv.startIndex..., in: srv)),
               let rNum = Range(match.range(at: 1), in: srv),
               let v = Double(String(srv[rNum]).replacingOccurrences(of: ",", with: ".")),
               v >= 3.0 && v <= 200.0 {
                if let pw = packWeightG, abs(v - pw) < 1.5, pw >= 80.0 {
                    return nil
                }
                return round1(v)
            }
        }

        let singleItemPat = #"(батончик|сырок|круассан|пирожное|онигири|сэндвич)"#
        if !isBulk, let pw = packWeightG, pw >= 15.0 && pw <= 110.0,
           combined.range(of: singleItemPat, options: .regularExpression) != nil {
            return round1(pw)
        }
        return nil
    }

    private func fetchBarcodeOnlineCascade(_ cleanCode: String, completion: @escaping @Sendable ([String: Any]?) -> Void) {
        let fields = "code,product_name,product_name_ru,brands,nutriments,quantity,product_quantity,serving_size,serving_quantity"
        guard let encoded = cleanCode.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            completion(nil)
            return
        }
        let worldUrl = "https://world.openfoodfacts.org/api/v2/product/\(encoded).json?fields=\(fields)"
        let ruUrl = "https://ru.openfoodfacts.org/api/v0/product/\(encoded).json"

        fetchBarcodeFromOFFEndpoint(urlString: worldUrl, cleanCode: cleanCode, timeout: 6.5) { [weak self] worldItem in
            guard let self = self else {
                completion(worldItem)
                return
            }
            if let item = worldItem, (item["hasEmptyMacros"] as? Bool) != true {
                completion(item)
                return
            }
            // Retry RU mirror (often has Cyrillic names/nutriments even when world v2 fails or is incomplete)
            self.fetchBarcodeFromOFFEndpoint(urlString: ruUrl, cleanCode: cleanCode, timeout: 6.5) { [weak self] ruItem in
                guard let self = self else {
                    completion(ruItem ?? worldItem)
                    return
                }
                if let item = ruItem, (item["hasEmptyMacros"] as? Bool) != true {
                    completion(item)
                    return
                }
                let partialOff = ruItem ?? worldItem
                if partialOff != nil {
                    completion(partialOff)
                    return
                }
                // Last-resort Russian barcode directory (returns exact product name & pack weight for OCR/manual prefill)
                self.fetchBarcodeNameFromBarcodeListRU(cleanCode) { ruDirItem in
                    completion(ruDirItem)
                }
            }
        }
    }

    private func fetchBarcodeFromOFFEndpoint(
        urlString: String,
        cleanCode: String,
        timeout: TimeInterval,
        completion: @escaping @Sendable ([String: Any]?) -> Void
    ) {
        guard let url = URL(string: urlString) else {
            completion(nil)
            return
        }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("FormApp/3.5 (iOS)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        urlSession.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self,
                  error == nil,
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["status"] as? Int) == 1,
                  let prod = json["product"] as? [String: Any] else {
                completion(nil)
                return
            }
            completion(self.parseOFFProduct(prod, cleanCode: cleanCode))
        }.resume()
    }

    private func parseOFFProduct(_ prod: [String: Any], cleanCode: String) -> [String: Any]? {
        let rawNameRu = (prod["product_name_ru"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawName = (prod["product_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseName = !rawNameRu.isEmpty ? rawNameRu : rawName
        guard !baseName.isEmpty else { return nil }

        let rawBrand = ((prod["brands"] as? String) ?? "")
            .split(separator: ",")
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""

        let fullName: String
        if !rawBrand.isEmpty && !baseName.lowercased().contains(rawBrand.lowercased()) {
            fullName = "\(rawBrand) \(baseName)"
        } else {
            fullName = baseName
        }

        let nut = (prod["nutriments"] as? [String: Any]) ?? [:]
        let p100 = round1(max(0, Self.num(nut["proteins_100g"]) ?? Self.num(nut["proteins_value"]) ?? Self.num(nut["proteins"]) ?? 0))
        let f100 = round1(max(0, Self.num(nut["fat_100g"]) ?? Self.num(nut["fat_value"]) ?? Self.num(nut["fat"]) ?? 0))
        let c100 = round1(max(0, Self.num(nut["carbohydrates_100g"]) ?? Self.num(nut["carbohydrates_value"]) ?? Self.num(nut["carbohydrates"]) ?? 0))

        var cal100 = Self.num(nut["energy-kcal_100g"]) ?? Self.num(nut["energy-kcal_value"]) ?? Self.num(nut["energy-kcal"]) ?? 0
        if cal100 <= 0, let kj = Self.num(nut["energy-kj_100g"]) ?? Self.num(nut["energy-kj_value"]) ?? Self.num(nut["energy_100g"]) ?? Self.num(nut["energy_value"]), kj > 0 {
            cal100 = kj / 4.184
        }
        let atwater = 4.0 * p100 + 9.0 * f100 + 4.0 * c100
        if cal100 <= 0 && atwater >= 5.0 {
            cal100 = atwater
        }
        let calInt = Int(cal100.rounded())

        let hasEmptyMacros = (calInt <= 0 && p100 <= 0 && f100 <= 0 && c100 <= 0) || (p100 + f100 + c100 > 105.0) || calInt > 950

        var packW = parseGramsFromWeightString(prod["quantity"] as? String)
        if packW == nil, let pq = Self.num(prod["product_quantity"]), pq >= 5.0 && pq <= 5000.0 {
            packW = pq.rounded()
        }
        if packW == nil {
            packW = parseGramsFromWeightString(fullName)
        }
        let pieceW = parsePieceWeightFromOFF(
            name: baseName,
            brand: rawBrand,
            servingSize: prod["serving_size"] as? String,
            packWeightG: packW
        )
        let unitLabel = pieceW != nil ? "шт" : (packW != nil ? "уп" : "г")

        var item: [String: Any] = [
            "barcode": cleanCode,
            "name": fullName,
            "brand": rawBrand,
            "cal100": max(0, calInt),
            "p100": p100,
            "f100": f100,
            "c100": c100,
            "disabledPiece": false,
            "unitLabel": unitLabel,
            "source": "OpenFoodFacts",
            "hasEmptyMacros": hasEmptyMacros
        ]
        if let pw = packW { item["packWeightG"] = pw }
        if let piw = pieceW { item["pieceWeightG"] = piw }
        return item
    }

    private func fetchBarcodeNameFromBarcodeListRU(
        _ cleanCode: String,
        completion: @escaping @Sendable ([String: Any]?) -> Void
    ) {
        guard let encoded = cleanCode.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://barcode-list.ru/barcode/RU/%D0%9F%D0%BE%D0%B8%D1%81%D0%BA.htm?barcode=\(encoded)") else {
            completion(nil)
            return
        }

        var req = URLRequest(url: url, timeoutInterval: 5.0)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        urlSession.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self,
                  error == nil,
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let data = data,
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1251) else {
                completion(nil)
                return
            }

            guard let rawTitle = self.extractFirstProductNameFromBarcodeListHTML(html) else {
                completion(nil)
                return
            }

            let packW = self.parseGramsFromWeightString(rawTitle)
            var item: [String: Any] = [
                "barcode": cleanCode,
                "name": rawTitle,
                "brand": "",
                "cal100": 0,
                "p100": 0.0,
                "f100": 0.0,
                "c100": 0.0,
                "disabledPiece": false,
                "unitLabel": packW != nil ? "уп" : "г",
                "source": "barcode-list.ru",
                "hasEmptyMacros": true
            ]
            if let pw = packW { item["packWeightG"] = pw }
            completion(item)
        }.resume()
    }

    private func extractFirstProductNameFromBarcodeListHTML(_ html: String) -> String? {
        // Locate table.randomBarcodes and extract 3rd <td> of first data row
        guard let tableRange = html.range(of: "randomBarcodes", options: .caseInsensitive) else {
            return nil
        }
        let tail = String(html[tableRange.lowerBound...])
        let rowPattern = #"<tr[^>]*>\s*<td[^>]*>\s*1\s*</td>\s*<td[^>]*>.*?</td>\s*<td[^>]*>(.*?)</td>"#
        guard let regex = try? NSRegularExpression(pattern: rowPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)),
              let rCell = Range(match.range(at: 1), in: tail) else {
            return nil
        }
        var text = String(tail[rCell])
        // Strip nested HTML tags
        if let tagRx = try? NSRegularExpression(pattern: "<[^>]+>", options: []) {
            text = tagRx.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        let entities: [(String, String)] = [
            ("&quot;", "\""), ("&laquo;", "«"), ("&raquo;", "»"),
            ("&amp;", "&"), ("&nbsp;", " "), ("&#39;", "'"), ("&apos;", "'")
        ]
        for (k, v) in entities {
            text = text.replacingOccurrences(of: k, with: v)
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Reject placeholder / not-found text
        let lower = text.lowercased()
        if text.count < 3 || lower.contains("не найден") || lower.contains("добавить") || lower.contains("наименование") {
            return nil
        }
        // Soft-normalize screaming ALL CAPS Russian titles into readable sentence case
        let letters = text.filter { $0.isLetter }
        let upperCount = letters.filter { $0.isUppercase }.count
        if letters.count >= 6 && Double(upperCount) / Double(letters.count) > 0.85 {
            let lowered = text.lowercased()
            text = lowered.prefix(1).uppercased() + lowered.dropFirst()
        }
        return text
    }

    private static func num(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d.isFinite ? d : nil }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String {
            return Double(s.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    // MARK: - User Product Upsert

    func upsertUserProduct(_ payload: [String: Any], completion: @escaping @Sendable (Bool) -> Void) {
        let rawName = ((payload["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawName.isEmpty else {
            completion(false)
            return
        }
        let brand = ((payload["brand"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let barcode = cleanBarcode(payload["barcode"] as? String)
        let cal100 = max(0, Self.num(payload["cal100"] ?? payload["cal"]) ?? 0)
        let p100 = round1(max(0, Self.num(payload["p100"] ?? payload["p"]) ?? 0))
        let f100 = round1(max(0, Self.num(payload["f100"] ?? payload["f"]) ?? 0))
        let c100 = round1(max(0, Self.num(payload["c100"] ?? payload["c"]) ?? 0))
        guard cal100 > 0 || p100 > 0 || f100 > 0 || c100 > 0 else {
            completion(false)
            return
        }

        let packW = Self.num(payload["packWeightG"] ?? payload["packageNetWeight"])
        let disabledPiece = (payload["disabledPiece"] as? Bool) ?? ((payload["isPiece"] as? Bool) == false && payload["standardUnitWeight"] is NSNull)
        let pieceWRaw = Self.num(payload["pieceWeightG"] ?? payload["pieceWeight"])
        let pieceW = (!disabledPiece && (pieceWRaw ?? 0) > 0) ? round1(pieceWRaw!) : nil
        let unitLabel = (payload["unitLabel"] as? String) ?? (pieceW != nil ? "шт" : (packW != nil ? "уп" : "г"))
        let source = (payload["source"] as? String) ?? "Моя база"
        let popularity = Int(Self.num(payload["popularity"]) ?? 6000)

        dbQueue.async { [weak self] in
            guard let self = self else {
                completion(false)
                return
            }
            self.ensureDatabasesOpen()
            guard let udb = self.userDb else {
                completion(false)
                return
            }

            let normKey = self.normalizeText(rawName)
            guard !normKey.isEmpty else {
                completion(false)
                return
            }
            let searchNorm = self.enrichSearchNorm(name: rawName, brand: brand)
            let nowTs = Int64(Date().timeIntervalSince1970)

            var existingId: Int64? = nil
            if let bc = barcode {
                var findStmt: OpaquePointer?
                if sqlite3_prepare_v2(udb, "SELECT id FROM user_products WHERE barcode = ? LIMIT 1", -1, &findStmt, nil) == SQLITE_OK {
                    self.bindText(findStmt, index: 1, value: bc)
                    if sqlite3_step(findStmt) == SQLITE_ROW {
                        existingId = sqlite3_column_int64(findStmt, 0)
                    }
                }
                sqlite3_finalize(findStmt)
            }
            if existingId == nil {
                var findStmt: OpaquePointer?
                if sqlite3_prepare_v2(udb, "SELECT id FROM user_products WHERE norm_key = ? LIMIT 1", -1, &findStmt, nil) == SQLITE_OK {
                    self.bindText(findStmt, index: 1, value: normKey)
                    if sqlite3_step(findStmt) == SQLITE_ROW {
                        existingId = sqlite3_column_int64(findStmt, 0)
                    }
                }
                sqlite3_finalize(findStmt)
            }

            var targetId: Int64 = 0
            if let eid = existingId {
                let updSQL = """
                UPDATE user_products
                SET barcode = COALESCE(?, barcode),
                    name = ?, brand = ?, search_norm = ?,
                    cal100 = ?, p100 = ?, f100 = ?, c100 = ?,
                    pack_weight_g = COALESCE(?, pack_weight_g),
                    piece_weight_g = ?,
                    disabled_piece = ?,
                    unit_label = ?,
                    popularity = MAX(popularity, ?),
                    source = ?,
                    updated_at = ?
                WHERE id = ?
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(udb, updSQL, -1, &stmt, nil) == SQLITE_OK else {
                    completion(false)
                    return
                }
                self.bindText(stmt, index: 1, value: barcode)
                self.bindText(stmt, index: 2, value: rawName)
                self.bindText(stmt, index: 3, value: brand)
                self.bindText(stmt, index: 4, value: searchNorm)
                sqlite3_bind_double(stmt, 5, cal100)
                sqlite3_bind_double(stmt, 6, p100)
                sqlite3_bind_double(stmt, 7, f100)
                sqlite3_bind_double(stmt, 8, c100)
                self.bindOptionalDouble(stmt, index: 9, value: packW)
                self.bindOptionalDouble(stmt, index: 10, value: pieceW)
                sqlite3_bind_int(stmt, 11, disabledPiece ? 1 : 0)
                self.bindText(stmt, index: 12, value: unitLabel)
                sqlite3_bind_int(stmt, 13, Int32(popularity))
                self.bindText(stmt, index: 14, value: source)
                sqlite3_bind_int64(stmt, 15, nowTs)
                sqlite3_bind_int64(stmt, 16, eid)
                let rc = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
                guard rc == SQLITE_DONE else {
                    completion(false)
                    return
                }
                targetId = eid
            } else {
                let insSQL = """
                INSERT INTO user_products (
                    norm_key, barcode, name, brand, search_norm,
                    cal100, p100, f100, c100,
                    pack_weight_g, piece_weight_g, disabled_piece,
                    unit_label, popularity, source, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(udb, insSQL, -1, &stmt, nil) == SQLITE_OK else {
                    completion(false)
                    return
                }
                self.bindText(stmt, index: 1, value: normKey)
                self.bindText(stmt, index: 2, value: barcode)
                self.bindText(stmt, index: 3, value: rawName)
                self.bindText(stmt, index: 4, value: brand)
                self.bindText(stmt, index: 5, value: searchNorm)
                sqlite3_bind_double(stmt, 6, cal100)
                sqlite3_bind_double(stmt, 7, p100)
                sqlite3_bind_double(stmt, 8, f100)
                sqlite3_bind_double(stmt, 9, c100)
                self.bindOptionalDouble(stmt, index: 10, value: packW)
                self.bindOptionalDouble(stmt, index: 11, value: pieceW)
                sqlite3_bind_int(stmt, 12, disabledPiece ? 1 : 0)
                self.bindText(stmt, index: 13, value: unitLabel)
                sqlite3_bind_int(stmt, 14, Int32(popularity))
                self.bindText(stmt, index: 15, value: source)
                sqlite3_bind_int64(stmt, 16, nowTs)
                let rc = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
                guard rc == SQLITE_DONE else {
                    completion(false)
                    return
                }
                targetId = sqlite3_last_insert_rowid(udb)
            }

            if targetId > 0 {
                var delFts: OpaquePointer?
                if sqlite3_prepare_v2(udb, "DELETE FROM user_products_fts WHERE rowid = ?", -1, &delFts, nil) == SQLITE_OK {
                    sqlite3_bind_int64(delFts, 1, targetId)
                    sqlite3_step(delFts)
                }
                sqlite3_finalize(delFts)

                var insFts: OpaquePointer?
                if sqlite3_prepare_v2(udb, "INSERT INTO user_products_fts(rowid, search_norm, brand) VALUES (?, ?, ?)", -1, &insFts, nil) == SQLITE_OK {
                    sqlite3_bind_int64(insFts, 1, targetId)
                    self.bindText(insFts, index: 2, value: searchNorm)
                    self.bindText(insFts, index: 3, value: brand)
                    sqlite3_step(insFts)
                }
                sqlite3_finalize(insFts)
            }
            completion(true)
        }
    }

    func getStats(completion: @escaping ([String: Any]) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self else {
                completion(["catalogCount": 0, "userCount": 0, "dbReady": false])
                return
            }
            self.ensureDatabasesOpen()

            var catalogCount = 0
            if let cdb = self.catalogDb {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(cdb, "SELECT COUNT(*) FROM products", -1, &stmt, nil) == SQLITE_OK {
                    if sqlite3_step(stmt) == SQLITE_ROW {
                        catalogCount = Int(sqlite3_column_int64(stmt, 0))
                    }
                }
                sqlite3_finalize(stmt)
            }

            var userCount = 0
            if let udb = self.userDb {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(udb, "SELECT COUNT(*) FROM user_products", -1, &stmt, nil) == SQLITE_OK {
                    if sqlite3_step(stmt) == SQLITE_ROW {
                        userCount = Int(sqlite3_column_int64(stmt, 0))
                    }
                }
                sqlite3_finalize(stmt)
            }

            completion([
                "catalogCount": catalogCount,
                "userCount": userCount,
                "dbReady": (self.catalogDb != nil)
            ])
        }
    }

    func exportUserProducts(completion: @escaping ([[String: Any]]) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self else {
                completion([])
                return
            }
            self.ensureDatabasesOpen()
            guard let udb = self.userDb else {
                completion([])
                return
            }

            let sql = """
            SELECT norm_key, barcode, name, brand, cal100, p100, f100, c100,
                   pack_weight_g, piece_weight_g, disabled_piece, unit_label,
                   popularity, source, updated_at
            FROM user_products
            ORDER BY updated_at DESC, id DESC
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(udb, sql, -1, &stmt, nil) == SQLITE_OK else {
                completion([])
                return
            }
            defer { sqlite3_finalize(stmt) }

            var out: [[String: Any]] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                var row: [String: Any] = [
                    "normKey": self.stringCol(stmt, col: 0),
                    "name": self.stringCol(stmt, col: 2),
                    "brand": self.stringCol(stmt, col: 3),
                    "cal100": self.round1(sqlite3_column_double(stmt, 4)),
                    "p100": self.round1(sqlite3_column_double(stmt, 5)),
                    "f100": self.round1(sqlite3_column_double(stmt, 6)),
                    "c100": self.round1(sqlite3_column_double(stmt, 7)),
                    "disabledPiece": sqlite3_column_int(stmt, 10) != 0,
                    "unitLabel": self.stringCol(stmt, col: 11),
                    "popularity": Int(sqlite3_column_int(stmt, 12)),
                    "source": self.stringCol(stmt, col: 13),
                    "updatedAt": Int64(sqlite3_column_int64(stmt, 14))
                ]
                if let bc = self.stringOrNil(stmt, col: 1), !bc.isEmpty {
                    row["barcode"] = bc
                }
                if let packW = self.doubleOrNil(stmt, col: 8), packW > 0 {
                    row["packWeightG"] = self.round1(packW)
                }
                if let pieceW = self.doubleOrNil(stmt, col: 9), pieceW > 0 {
                    row["pieceWeightG"] = self.round1(pieceW)
                    row["isPiece"] = sqlite3_column_int(stmt, 10) == 0
                } else {
                    row["isPiece"] = false
                }
                out.append(row)
            }
            completion(out)
        }
    }

    func importUserProducts(_ items: [[String: Any]], completion: @escaping ([String: Any]) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self else {
                completion(["ok": false, "imported": 0, "totalUserCount": 0])
                return
            }
            self.ensureDatabasesOpen()
            guard let udb = self.userDb else {
                completion(["ok": false, "imported": 0, "totalUserCount": 0])
                return
            }

            if items.isEmpty {
                var totalCount = 0
                var countStmt: OpaquePointer?
                if sqlite3_prepare_v2(udb, "SELECT COUNT(*) FROM user_products", -1, &countStmt, nil) == SQLITE_OK {
                    if sqlite3_step(countStmt) == SQLITE_ROW {
                        totalCount = Int(sqlite3_column_int64(countStmt, 0))
                    }
                }
                sqlite3_finalize(countStmt)
                completion(["ok": true, "imported": 0, "totalUserCount": totalCount])
                return
            }

            guard sqlite3_exec(udb, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil) == SQLITE_OK else {
                completion(["ok": false, "imported": 0, "totalUserCount": 0])
                return
            }

            var imported = 0
            var txFailed = false
            let fallbackTs = Int64(Date().timeIntervalSince1970)

            for raw in items {
                let rawName = (raw["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if rawName.isEmpty { continue }

                let brand = (raw["brand"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let barcode = self.cleanBarcode(raw["barcode"] as? String)
                let cal100 = Self.num(raw["cal100"] ?? raw["cal"]) ?? 0
                let p100 = Self.num(raw["p100"] ?? raw["p"]) ?? 0
                let f100 = Self.num(raw["f100"] ?? raw["f"]) ?? 0
                let c100 = Self.num(raw["c100"] ?? raw["c"]) ?? 0
                if cal100 <= 0 && p100 <= 0 && f100 <= 0 && c100 <= 0 { continue }

                let disabledPiece = (raw["disabledPiece"] as? Bool) ?? ((raw["disabledPiece"] as? NSNumber)?.boolValue ?? false)
                let packW = Self.num(raw["packWeightG"] ?? raw["packageNetWeight"])
                let rawPieceW = disabledPiece ? nil : Self.num(raw["pieceWeightG"] ?? raw["pieceWeight"] ?? raw["standardUnitWeight"])
                let pieceW = (rawPieceW != nil && rawPieceW! > 0) ? rawPieceW : nil
                let unitLabel = (raw["unitLabel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? (pieceW != nil ? "шт" : ((packW ?? 0) > 0 ? "уп" : "г"))
                let popularity = max(5000, Int(Self.num(raw["popularity"]) ?? 5000))
                let source = (raw["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? (raw["source"] as? String ?? "Моя база")
                    : "Моя база"
                let updatedAt = Int64(Self.num(raw["updatedAt"]) ?? Double(fallbackTs))

                let providedNormKey = (raw["normKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let computedNorm = self.normalizeText(brand.isEmpty ? rawName : "\(brand) \(rawName)")
                let normKey: String = {
                    if let k = providedNormKey, !k.isEmpty { return k }
                    if let bc = barcode { return "bc:\(bc)" }
                    return "nm:\(computedNorm)"
                }()
                let searchNorm = self.enrichSearchNorm(name: rawName, brand: brand)

                var existingId: Int64?
                if let bc = barcode {
                    var findStmt: OpaquePointer?
                    if sqlite3_prepare_v2(udb, "SELECT id FROM user_products WHERE barcode = ? LIMIT 1", -1, &findStmt, nil) == SQLITE_OK {
                        self.bindText(findStmt, index: 1, value: bc)
                        if sqlite3_step(findStmt) == SQLITE_ROW {
                            existingId = sqlite3_column_int64(findStmt, 0)
                        }
                    }
                    sqlite3_finalize(findStmt)
                }
                if existingId == nil {
                    var findStmt: OpaquePointer?
                    if sqlite3_prepare_v2(udb, "SELECT id FROM user_products WHERE norm_key = ? LIMIT 1", -1, &findStmt, nil) == SQLITE_OK {
                        self.bindText(findStmt, index: 1, value: normKey)
                        if sqlite3_step(findStmt) == SQLITE_ROW {
                            existingId = sqlite3_column_int64(findStmt, 0)
                        }
                    }
                    sqlite3_finalize(findStmt)
                }

                var targetId: Int64 = 0
                if let eid = existingId {
                    let updSQL = """
                    UPDATE user_products
                    SET barcode = COALESCE(?, barcode),
                        name = ?, brand = ?, search_norm = ?,
                        cal100 = ?, p100 = ?, f100 = ?, c100 = ?,
                        pack_weight_g = COALESCE(?, pack_weight_g),
                        piece_weight_g = ?,
                        disabled_piece = ?,
                        unit_label = ?,
                        popularity = MAX(popularity, ?),
                        source = ?,
                        updated_at = MAX(updated_at, ?)
                    WHERE id = ?
                    """
                    var stmt: OpaquePointer?
                    guard sqlite3_prepare_v2(udb, updSQL, -1, &stmt, nil) == SQLITE_OK else {
                        txFailed = true
                        break
                    }
                    self.bindText(stmt, index: 1, value: barcode)
                    self.bindText(stmt, index: 2, value: rawName)
                    self.bindText(stmt, index: 3, value: brand)
                    self.bindText(stmt, index: 4, value: searchNorm)
                    sqlite3_bind_double(stmt, 5, cal100)
                    sqlite3_bind_double(stmt, 6, p100)
                    sqlite3_bind_double(stmt, 7, f100)
                    sqlite3_bind_double(stmt, 8, c100)
                    self.bindOptionalDouble(stmt, index: 9, value: packW)
                    self.bindOptionalDouble(stmt, index: 10, value: pieceW)
                    sqlite3_bind_int(stmt, 11, disabledPiece ? 1 : 0)
                    self.bindText(stmt, index: 12, value: unitLabel)
                    sqlite3_bind_int(stmt, 13, Int32(popularity))
                    self.bindText(stmt, index: 14, value: source)
                    sqlite3_bind_int64(stmt, 15, updatedAt)
                    sqlite3_bind_int64(stmt, 16, eid)
                    let rc = sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                    if rc != SQLITE_DONE {
                        txFailed = true
                        break
                    }
                    targetId = eid
                } else {
                    let insSQL = """
                    INSERT INTO user_products (
                        norm_key, barcode, name, brand, search_norm,
                        cal100, p100, f100, c100,
                        pack_weight_g, piece_weight_g, disabled_piece,
                        unit_label, popularity, source, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """
                    var stmt: OpaquePointer?
                    guard sqlite3_prepare_v2(udb, insSQL, -1, &stmt, nil) == SQLITE_OK else {
                        txFailed = true
                        break
                    }
                    self.bindText(stmt, index: 1, value: normKey)
                    self.bindText(stmt, index: 2, value: barcode)
                    self.bindText(stmt, index: 3, value: rawName)
                    self.bindText(stmt, index: 4, value: brand)
                    self.bindText(stmt, index: 5, value: searchNorm)
                    sqlite3_bind_double(stmt, 6, cal100)
                    sqlite3_bind_double(stmt, 7, p100)
                    sqlite3_bind_double(stmt, 8, f100)
                    sqlite3_bind_double(stmt, 9, c100)
                    self.bindOptionalDouble(stmt, index: 10, value: packW)
                    self.bindOptionalDouble(stmt, index: 11, value: pieceW)
                    sqlite3_bind_int(stmt, 12, disabledPiece ? 1 : 0)
                    self.bindText(stmt, index: 13, value: unitLabel)
                    sqlite3_bind_int(stmt, 14, Int32(popularity))
                    self.bindText(stmt, index: 15, value: source)
                    sqlite3_bind_int64(stmt, 16, updatedAt)
                    let rc = sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                    if rc != SQLITE_DONE {
                        txFailed = true
                        break
                    }
                    targetId = sqlite3_last_insert_rowid(udb)
                }

                if targetId > 0 {
                    var delFts: OpaquePointer?
                    if sqlite3_prepare_v2(udb, "DELETE FROM user_products_fts WHERE rowid = ?", -1, &delFts, nil) == SQLITE_OK {
                        sqlite3_bind_int64(delFts, 1, targetId)
                        sqlite3_step(delFts)
                    }
                    sqlite3_finalize(delFts)

                    var insFts: OpaquePointer?
                    if sqlite3_prepare_v2(udb, "INSERT INTO user_products_fts(rowid, search_norm, brand) VALUES (?, ?, ?)", -1, &insFts, nil) == SQLITE_OK {
                        sqlite3_bind_int64(insFts, 1, targetId)
                        self.bindText(insFts, index: 2, value: searchNorm)
                        self.bindText(insFts, index: 3, value: brand)
                        sqlite3_step(insFts)
                    }
                    sqlite3_finalize(insFts)
                }
                imported += 1
            }

            if txFailed {
                sqlite3_exec(udb, "ROLLBACK", nil, nil, nil)
                completion(["ok": false, "imported": 0, "totalUserCount": 0])
                return
            }

            sqlite3_exec(udb, "COMMIT", nil, nil, nil)

            var totalCount = 0
            var countStmt: OpaquePointer?
            if sqlite3_prepare_v2(udb, "SELECT COUNT(*) FROM user_products", -1, &countStmt, nil) == SQLITE_OK {
                if sqlite3_step(countStmt) == SQLITE_ROW {
                    totalCount = Int(sqlite3_column_int64(countStmt, 0))
                }
            }
            sqlite3_finalize(countStmt)
            completion(["ok": true, "imported": imported, "totalUserCount": totalCount])
        }
    }
}
