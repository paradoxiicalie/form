import Foundation
import CoreGraphics
import Vision

/// Single OCR block in Vision normalized coordinates (origin at bottom-left, 0...1).
nonisolated struct RecognizedTextBlock: Sendable {
    let text: String
    let boundingBox: CGRect
    let confidence: Float
}

/// Deterministic nutrition facts extracted from an offline Russian/English label scan.
nonisolated struct ParsedNutritionLabel: Sendable, Equatable {
    var cal100: Int
    var p100: Double
    var f100: Double
    var c100: Double
    var packWeightG: Double?
    var kcalEstimated: Bool
    var suggestedName: String?
}

/// Geometry-aware, deterministic parser for Russian & English nutrition labels.
/// Zero AI and zero network dependencies.
nonisolated enum NutritionLabelParser {

    private struct ReconstructedRow {
        var blocks: [RecognizedTextBlock]
        var avgMidY: CGFloat
        var avgHeight: CGFloat

        var rawText: String {
            blocks.map(\.text).joined(separator: " ")
        }
    }

    private struct TableColumnHints {
        var col100X: CGFloat?
        var colServingX: CGFloat?
        var col100Order: Int = 0 // 0 = first value per row, 1 = second value per row
    }

    private struct ValueCandidate {
        let value: Double
        let midX: CGFloat
    }

    // MARK: - Public API

    static func parse(observations: [VNRecognizedTextObservation]) -> ParsedNutritionLabel? {
        let blocks: [RecognizedTextBlock] = observations.compactMap { obs in
            guard let top = obs.topCandidates(1).first, top.confidence >= 0.15 else { return nil }
            let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return RecognizedTextBlock(text: trimmed, boundingBox: obs.boundingBox, confidence: top.confidence)
        }
        return parse(blocks: blocks)
    }

    static func parse(blocks: [RecognizedTextBlock]) -> ParsedNutritionLabel? {
        guard !blocks.isEmpty else { return nil }

        let rows = reconstructRows(from: blocks)
        let colHints = detectColumnHints(in: rows)

        var p100: Double?
        var f100: Double?
        var c100: Double?
        var explicitKcal: Int?
        var explicitKj: Double?
        var packWeightG: Double?
        var hasExplicitZeroProduct = false

        for rowIdx in rows.indices {
            let row = rows[rowIdx]
            let rowNormalized = normalizeOCR(row.rawText)

            // Net weight / volume ("Масса нетто 100 г", "Объем 0,5 л", etc.)
            if packWeightG == nil {
                if let w = extractNetWeight(rows: rows, at: rowIdx) {
                    packWeightG = w
                }
            }

            // Split inline multi-clause lines on ';'
            let clauses = rowNormalized.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespaces) }

            if clauses.count > 1 {
                for clause in clauses {
                    processClause(
                        clause,
                        rowBlocks: row.blocks,
                        isMultiClauseRow: true,
                        colHints: colHints,
                        p100: &p100,
                        f100: &f100,
                        c100: &c100,
                        explicitKcal: &explicitKcal,
                        explicitKj: &explicitKj,
                        hasExplicitZeroProduct: &hasExplicitZeroProduct
                    )
                }
            } else {
                processClause(
                    rowNormalized,
                    rowBlocks: row.blocks,
                    isMultiClauseRow: false,
                    colHints: colHints,
                    p100: &p100,
                    f100: &f100,
                    c100: &c100,
                    explicitKcal: &explicitKcal,
                    explicitKj: &explicitKj,
                    hasExplicitZeroProduct: &hasExplicitZeroProduct
                )
            }
        }

        // Convert kJ -> kcal ONLY if no explicit kcal was found anywhere
        var resolvedCal = explicitKcal
        if resolvedCal == nil, let kj = explicitKj, kj > 0 {
            let converted = Int((kj / 4.184).rounded())
            if converted >= 0 && converted <= 950 {
                resolvedCal = converted
            }
        }

        // Ensure enough signal was captured
        let macroCount = (p100 != nil ? 1 : 0) + (f100 != nil ? 1 : 0) + (c100 != nil ? 1 : 0)
        guard macroCount >= 2 || (macroCount >= 1 && resolvedCal != nil) else {
            return nil
        }

        var finalP = round1(max(0.0, p100 ?? 0.0))
        var finalF = round1(max(0.0, f100 ?? 0.0))
        var finalC = round1(max(0.0, c100 ?? 0.0))

        // Physics validation
        if finalP > 100.0 || finalF > 100.0 || finalC > 100.0 || (finalP + finalF + finalC) > 105.0 {
            return nil
        }

        let atwater = 4.0 * finalP + 9.0 * finalF + 4.0 * finalC
        var kcalEstimated = false
        let finalCal: Int

        if let cal = resolvedCal {
            if cal > 950 || cal < 0 {
                return nil
            }
            // If all 3 macros are known and explicit kcal deviates >45% from Atwater physics, fix with Atwater fallback
            if macroCount == 3 && atwater >= 20.0 {
                let ratioDiff = abs(Double(cal) - atwater) / atwater
                if ratioDiff > 0.45 {
                    finalCal = Int(atwater.rounded())
                    kcalEstimated = true
                } else {
                    finalCal = cal
                }
            } else if cal == 0 && atwater >= 10.0 {
                finalCal = Int(atwater.rounded())
                kcalEstimated = true
            } else {
                finalCal = cal
            }
        } else {
            finalCal = Int(atwater.rounded())
            kcalEstimated = true
        }

        guard finalCal <= 950 else { return nil }
        if finalCal == 0 && finalP == 0 && finalF == 0 && finalC == 0 && !hasExplicitZeroProduct {
            return nil
        }

        // Clean zero rounding noise
        if finalP < 0.05 { finalP = 0.0 }
        if finalF < 0.05 { finalF = 0.0 }
        if finalC < 0.05 { finalC = 0.0 }

        return ParsedNutritionLabel(
            cal100: finalCal,
            p100: finalP,
            f100: finalF,
            c100: finalC,
            packWeightG: packWeightG,
            kcalEstimated: kcalEstimated,
            suggestedName: nil
        )
    }

    // MARK: - Geometric Row Reconstruction

    private static func reconstructRows(from blocks: [RecognizedTextBlock]) -> [ReconstructedRow] {
        // Vision boundingBox origin is bottom-left -> top rows have larger midY
        let sortedTopDown = blocks.sorted { a, b in
            if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.002 {
                return a.boundingBox.midY > b.boundingBox.midY
            }
            return a.boundingBox.minX < b.boundingBox.minX
        }

        var rows: [ReconstructedRow] = []
        for block in sortedTopDown {
            let h = max(0.012, block.boundingBox.height)
            var bestIdx: Int?
            var bestDist = CGFloat.greatestFiniteMagnitude

            for idx in rows.indices {
                let row = rows[idx]
                let tol = max(0.014, min(row.avgHeight, h) * 0.65)
                let dist = abs(block.boundingBox.midY - row.avgMidY)
                if dist <= tol && dist < bestDist {
                    bestDist = dist
                    bestIdx = idx
                }
            }

            if let idx = bestIdx {
                var row = rows[idx]
                let n = CGFloat(row.blocks.count)
                row.avgMidY = (row.avgMidY * n + block.boundingBox.midY) / (n + 1.0)
                row.avgHeight = (row.avgHeight * n + h) / (n + 1.0)
                row.blocks.append(block)
                rows[idx] = row
            } else {
                rows.append(ReconstructedRow(blocks: [block], avgMidY: block.boundingBox.midY, avgHeight: h))
            }
        }

        for idx in rows.indices {
            rows[idx].blocks.sort { $0.boundingBox.minX < $1.boundingBox.minX }
        }
        return rows
    }

    private static func detectColumnHints(in rows: [ReconstructedRow]) -> TableColumnHints {
        var hints = TableColumnHints()
        for row in rows {
            var x100: CGFloat?
            var xServ: CGFloat?
            var pos100: Int?
            var posServ: Int?

            let text = normalizeOCR(row.rawText)
            let isHeaderRow = text.contains("100") && (text.contains("порц") || text.contains("serv") || text.contains("упаков") || text.contains("шт"))

            for block in row.blocks {
                let bt = normalizeOCR(block.text)
                if bt.range(of: #"(?:на|в|per)?\s*100\s*(?:г|гр|мл|g|ml)\b"#, options: .regularExpression) != nil {
                    x100 = block.boundingBox.midX
                } else if bt.range(of: #"(?:порц|serv|упаков|\b1\s*шт\b|на\s*\d{1,2}\s*(?:г|g)\b)"#, options: .regularExpression) != nil {
                    xServ = block.boundingBox.midX
                }
            }

            if let r100 = text.range(of: #"100\s*(?:г|гр|мл|g|ml)\b"#, options: .regularExpression) {
                pos100 = text.distance(from: text.startIndex, to: r100.lowerBound)
            }
            if let rServ = text.range(of: #"(?:на\s*)?(?:порц|serv|\d{1,2}\s*(?:г|g)\b)"#, options: .regularExpression), !text[rServ].contains("100") {
                posServ = text.distance(from: text.startIndex, to: rServ.lowerBound)
            }

            if let a = x100, let b = xServ, abs(a - b) > 0.08 {
                hints.col100X = a
                hints.colServingX = b
                hints.col100Order = (a <= b) ? 0 : 1
                break
            } else if isHeaderRow, let p1 = pos100, let p2 = posServ {
                hints.col100Order = (p1 <= p2) ? 0 : 1
                if let a = x100 { hints.col100X = a }
                if let b = xServ { hints.colServingX = b }
                break
            } else if x100 != nil && hints.col100X == nil && row.blocks.count >= 2 {
                // Remember 100g header X even if serving column header is slightly above/below
                hints.col100X = x100
            }
        }
        return hints
    }

    // MARK: - Clause & Nutrient Parsing

    private static func processClause(
        _ rawClause: String,
        rowBlocks: [RecognizedTextBlock],
        isMultiClauseRow: Bool,
        colHints: TableColumnHints,
        p100: inout Double?,
        f100: inout Double?,
        c100: inout Double?,
        explicitKcal: inout Int?,
        explicitKj: inout Double?,
        hasExplicitZeroProduct: inout Bool
    ) {
        let clause = rawClause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clause.isEmpty else { return }

        // Handle inline multiple nutrients separated by commas ONLY when the same line lists multiple nutrients without semicolons
        // e.g. "жиры 12.5 г, в т.ч. насыщенные 4.2 г" or "белки 9 г, жиры 3 г, углеводы 50 г, 263 ккал"
        if !isMultiClauseRow && countNutrientKeywords(in: clause) >= 2 {
            let subSegments = splitInlineNutrients(clause)
            if subSegments.count >= 2 {
                for seg in subSegments {
                    processSingleSegment(
                        seg,
                        rowBlocks: rowBlocks,
                        allowRowBlockFallback: false,
                        colHints: colHints,
                        p100: &p100,
                        f100: &f100,
                        c100: &c100,
                        explicitKcal: &explicitKcal,
                        explicitKj: &explicitKj,
                        hasExplicitZeroProduct: &hasExplicitZeroProduct
                    )
                }
                return
            }
        }

        processSingleSegment(
            clause,
            rowBlocks: rowBlocks,
            allowRowBlockFallback: !isMultiClauseRow,
            colHints: colHints,
            p100: &p100,
            f100: &f100,
            c100: &c100,
            explicitKcal: &explicitKcal,
            explicitKj: &explicitKj,
            hasExplicitZeroProduct: &hasExplicitZeroProduct
        )
    }

    private static func countNutrientKeywords(in text: String) -> Int {
        let patterns = [
            #"\bбелк[а-я]*"#,
            #"\bжир[а-я]*"#,
            #"\bуглевод[а-я]*"#,
            #"\bккал\b"#,
            #"\bkcal\b"#,
            #"\bprotein\b"#,
            #"\bfat\b"#,
            #"\bcarb"#,
        ]
        var hits = 0
        for p in patterns {
            if text.range(of: p, options: .regularExpression) != nil {
                hits += 1
            }
        }
        return hits
    }

    private static func splitInlineNutrients(_ clause: String) -> [String] {
        // Split before nutrient/sub-item headers or on commas unless decimal comma (already normalized to dot)
        var text = clause
        // Truncate sub-item tails attached after comma
        text = text.replacingOccurrences(of: #",\s*(?=в\s*т\.?\s*ч|в\s*том\s*числе|из\s*них|из\s*которых|of\s*which)"#, with: " | ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+(?=(?:белк[а-я]*|жир[а-я]*|углевод[а-я]*|энергетическ[а-я]*|калорийн[а-я]*|protein|total\s*fat|carbohydrate[s]?)\b)"#, with: " | ", options: .regularExpression)
        return text.components(separatedBy: "|")
            .flatMap { $0.components(separatedBy: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func isIgnoredSubItem(_ text: String) -> Bool {
        // Explicit sub-item labels that must NEVER overwrite total fats or total carbs
        let ignoredPatterns = [
            #"^\s*(?:в\s*т\.?\s*ч\.?|в\s*том\s*числе|из\s*них|из\s*которых|of\s*which|including)\b"#,
            #"\b(?:насыщен|ненасыщен|мононенасыщ|полиненасыщ|транс[\s\-]?жир|saturated|monounsaturated|polyunsaturated|trans\s*fat)\b"#,
            #"\b(?:жирн[а-я]*\s+кислот|fatty\s+acids)\b"#,
            #"\b(?:пищев[а-я]*\s+волок|клетчатк|dietary\s+fiber|fibre|roughage)\b"#,
            #"\b(?:соль|натри[йя]|холестерин|крахмал|полиол|витамин|минерал|кальци|желез|калий|магний|salt|sodium|cholesterol|vitamin)\b"#,
        ]
        for pat in ignoredPatterns {
            if text.range(of: pat, options: .regularExpression) != nil {
                return true
            }
        }
        // Reject "сахар / сахара / добавленный сахар" ONLY when it is NOT prefaced by "углеводы"
        if text.range(of: #"\b(?:сахар[а-я]*|sugars?|добавленн[а-я]*\s+сахар)\b"#, options: .regularExpression) != nil &&
           text.range(of: #"\b(?:углевод[а-я]*|carb)"#, options: .regularExpression) == nil {
            return true
        }
        return false
    }

    private static func truncateSubItemTail(_ text: String) -> String {
        let cutMarkers = [
            #"в\s*т\.?\s*ч\.?"#,
            #"в\s*том\s*числе"#,
            #"из\s*них"#,
            #"из\s*которых"#,
            #"насыщенн"#,
            #"сахара"#,
            #"of\s*which"#,
            #"sugars"#,
        ]
        let combined = cutMarkers.joined(separator: "|")
        if let r = text.range(of: "(?:" + combined + ")", options: .regularExpression) {
            return String(text[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func stripPer100Phrases(_ text: String) -> String {
        var s = text
        let patterns = [
            #"(?:на|в|per)?\s*100\s*(?:г|гр|мл|g|ml)(?:\s*продукта)?"#,
            #"в\s*одной\s*порции\s*\(\s*\d+(?:\.\d+)?\s*(?:г|гр|мл|g|ml)\s*\)"#,
            #"на\s*порцию\s*\(?\s*\d+(?:\.\d+)?\s*(?:г|гр|мл|g|ml)\s*\)?"#,
            #"\b100\s*(?:г|гр|мл|g|ml)\b"#,
        ]
        for p in patterns {
            s = s.replacingOccurrences(of: p, with: " ", options: .regularExpression)
        }
        return s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    private static func processSingleSegment(
        _ segment: String,
        rowBlocks: [RecognizedTextBlock],
        allowRowBlockFallback: Bool,
        colHints: TableColumnHints,
        p100: inout Double?,
        f100: inout Double?,
        c100: inout Double?,
        explicitKcal: inout Int?,
        explicitKj: inout Double?,
        hasExplicitZeroProduct: inout Bool
    ) {
        if isIgnoredSubItem(segment) {
            return
        }

        // 1. Check energy (kcal vs kJ) first — energy rows often coexist with nothing else
        if let kcalVal = extractExplicitKcal(from: segment, colHints: colHints, rowBlocks: allowRowBlockFallback ? rowBlocks : nil) {
            if explicitKcal == nil {
                explicitKcal = kcalVal
                if kcalVal == 0 { hasExplicitZeroProduct = true }
            }
        }
        if explicitKj == nil, let kjVal = extractExplicitKj(from: segment, colHints: colHints, rowBlocks: allowRowBlockFallback ? rowBlocks : nil) {
            explicitKj = kjVal
        }

        // Truncate inline sub-item tails ("углеводы 58 г, в т.ч. сахара 14 г" -> "углеводы 58 г,")
        let cleanMain = stripPer100Phrases(truncateSubItemTail(segment))
        if cleanMain.isEmpty { return }

        // 2. Protein
        if p100 == nil && cleanMain.range(of: #"\b(?:белк[а-я]*|белок|protein[s]?)\b"#, options: .regularExpression) != nil {
            if let v = extractNutrientGrams(from: cleanMain, rowBlocks: allowRowBlockFallback ? rowBlocks : nil, colHints: colHints) {
                if v >= 0 && v <= 100 {
                    p100 = round1(v)
                    if v == 0 { hasExplicitZeroProduct = true }
                }
            }
            return
        }

        // 3. Fat
        if f100 == nil &&
           cleanMain.range(of: #"\b(?:жир[а-я]*|fat[s]?)\b"#, options: .regularExpression) != nil &&
           cleanMain.range(of: #"кислот"#, options: .regularExpression) == nil {
            if let v = extractNutrientGrams(from: cleanMain, rowBlocks: allowRowBlockFallback ? rowBlocks : nil, colHints: colHints) {
                if v >= 0 && v <= 100 {
                    f100 = round1(v)
                    if v == 0 { hasExplicitZeroProduct = true }
                }
            }
            return
        }

        // 4. Carbohydrates
        if c100 == nil && cleanMain.range(of: #"\b(?:углевод[а-я]*|carbohydrate[s]?|carbs?)\b"#, options: .regularExpression) != nil {
            if let v = extractNutrientGrams(from: cleanMain, rowBlocks: allowRowBlockFallback ? rowBlocks : nil, colHints: colHints) {
                if v >= 0 && v <= 100 {
                    c100 = round1(v)
                    if v == 0 { hasExplicitZeroProduct = true }
                }
            }
            return
        }
    }

    // MARK: - Value Extractors

    private static func extractExplicitKcal(from text: String, colHints: TableColumnHints, rowBlocks: [RecognizedTextBlock]?) -> Int? {
        // Explicit "298 ккал", "298.5 kcal", "ккал 298", "ккал: 298" — NEVER grabs kJ!
        let beforeUnitPattern = #"(\d+(?:\.\d+)?)\s*(?:ккал|ккап|kcal)\b"#
        let afterUnitPattern = #"(?:ккал|ккап|kcal)\s*[:\-–]?\s*(\d+(?:\.\d+)?)\b"#

        var candidates: [ValueCandidate] = []
        if let blocks = rowBlocks, !blocks.isEmpty {
            for b in blocks {
                let bt = normalizeOCR(b.text)
                for match in regexAllMatches(pattern: beforeUnitPattern, in: bt) {
                    if let v = Double(match), v >= 0 && v <= 950 {
                        candidates.append(ValueCandidate(value: v, midX: b.boundingBox.midX))
                    }
                }
                if candidates.isEmpty {
                    for match in regexAllMatches(pattern: afterUnitPattern, in: bt) {
                        if let v = Double(match), v >= 0 && v <= 950 {
                            candidates.append(ValueCandidate(value: v, midX: b.boundingBox.midX))
                        }
                    }
                }
            }
        }

        if candidates.isEmpty {
            for match in regexAllMatches(pattern: beforeUnitPattern, in: text) {
                if let v = Double(match), v >= 0 && v <= 950 {
                    candidates.append(ValueCandidate(value: v, midX: 0.5))
                }
            }
            if candidates.isEmpty {
                for match in regexAllMatches(pattern: afterUnitPattern, in: text) {
                    if let v = Double(match), v >= 0 && v <= 950 {
                        candidates.append(ValueCandidate(value: v, midX: 0.5))
                    }
                }
            }
        }

        // Tabular energy row without unit inside the numeric block, e.g. ["Энергетическая ценность (ккал)", "397", "119"]
        if candidates.isEmpty,
           text.range(of: #"(?:энергетич|калорийн|energy|calories)"#, options: .regularExpression) != nil,
           text.range(of: #"(?:ккал|kcal)"#, options: .regularExpression) != nil,
           text.range(of: #"(?:кдж|kj)"#, options: .regularExpression) == nil,
           let blocks = rowBlocks {
            let numericCandidates = extractNumericCandidatesFromBlocks(blocks, minVal: 0, maxVal: 950)
            if !numericCandidates.isEmpty {
                candidates = numericCandidates
            }
        }

        guard !candidates.isEmpty else { return nil }
        let chosen = pickColumnCandidate(candidates, colHints: colHints)
        return Int(chosen.rounded())
    }

    private static func extractExplicitKj(from text: String, colHints: TableColumnHints, rowBlocks: [RecognizedTextBlock]?) -> Double? {
        let patBefore = #"(\d+(?:\.\d+)?)\s*(?:кдж|kj)\b"#
        let patAfter = #"(?:кдж|kj)\s*[:\-–]?\s*(\d+(?:\.\d+)?)\b"#

        var candidates: [ValueCandidate] = []
        if let blocks = rowBlocks, !blocks.isEmpty {
            for b in blocks {
                let bt = normalizeOCR(b.text)
                for match in regexAllMatches(pattern: patBefore, in: bt) {
                    if let v = Double(match), v >= 1 && v <= 4200 {
                        candidates.append(ValueCandidate(value: v, midX: b.boundingBox.midX))
                    }
                }
                if candidates.isEmpty {
                    for match in regexAllMatches(pattern: patAfter, in: bt) {
                        if let v = Double(match), v >= 1 && v <= 4200 {
                            candidates.append(ValueCandidate(value: v, midX: b.boundingBox.midX))
                        }
                    }
                }
            }
        }

        if candidates.isEmpty {
            for match in regexAllMatches(pattern: patBefore, in: text) {
                if let v = Double(match), v >= 1 && v <= 4200 {
                    candidates.append(ValueCandidate(value: v, midX: 0.5))
                }
            }
            if candidates.isEmpty {
                for match in regexAllMatches(pattern: patAfter, in: text) {
                    if let v = Double(match), v >= 1 && v <= 4200 {
                        candidates.append(ValueCandidate(value: v, midX: 0.5))
                    }
                }
            }
        }

        guard !candidates.isEmpty else { return nil }
        return pickColumnCandidate(candidates, colHints: colHints)
    }

    private static func extractNutrientGrams(from cleanText: String, rowBlocks: [RecognizedTextBlock]?, colHints: TableColumnHints) -> Double? {
        // Prefer positional block matching when separate table columns exist
        if let blocks = rowBlocks, blocks.count >= 2 {
            let blockCandidates = extractNumericCandidatesFromBlocks(blocks, minVal: 0, maxVal: 100)
            if !blockCandidates.isEmpty {
                return pickColumnCandidate(blockCandidates, colHints: colHints)
            }
        }

        // Inline / single-block fallback
        let nums = regexAllMatches(pattern: #"(\d+(?:\.\d+)?)\s*(?:г|гр|g)?\b"#, in: cleanText)
            .compactMap(Double.init)
            .filter { $0 >= 0 && $0 <= 100 }
        guard !nums.isEmpty else { return nil }
        let idx = (nums.count > 1 && colHints.col100Order < nums.count) ? colHints.col100Order : 0
        return nums[idx]
    }

    private static func extractNumericCandidatesFromBlocks(_ blocks: [RecognizedTextBlock], minVal: Double, maxVal: Double) -> [ValueCandidate] {
        var result: [ValueCandidate] = []
        for b in blocks {
            var bt = stripPer100Phrases(normalizeOCR(truncateSubItemTail(b.text)))
            // Ignore blocks that are strictly ignored sub-items
            if isIgnoredSubItem(bt) { continue }
            // Remove standalone unit keywords after extracting numbers
            bt = bt.trimmingCharacters(in: .whitespacesAndNewlines)
            if bt.isEmpty { continue }
            let matches = regexAllMatches(pattern: #"(\d+(?:\.\d+)?)\s*(?:г|гр|g|ккал|kcal)?\b"#, in: bt)
            for m in matches {
                if let v = Double(m), v >= minVal && v <= maxVal {
                    result.append(ValueCandidate(value: v, midX: b.boundingBox.midX))
                }
            }
        }
        return result
    }

    private static func pickColumnCandidate(_ candidates: [ValueCandidate], colHints: TableColumnHints) -> Double {
        if candidates.count == 1 {
            return candidates[0].value
        }
        if let x100 = colHints.col100X {
            if let xServ = colHints.colServingX, abs(x100 - xServ) > 0.08 {
                if let best = candidates.min(by: { abs($0.midX - x100) < abs($1.midX - x100) }) {
                    return best.value
                }
            } else if let best = candidates.min(by: { abs($0.midX - x100) < abs($1.midX - x100) }),
                      abs(best.midX - x100) < 0.16 {
                return best.value
            }
        }
        let sortedByX = candidates.sorted { $0.midX < $1.midX }
        let idx = min(sortedByX.count - 1, max(0, colHints.col100Order))
        return sortedByX[idx].value
    }

    private static func extractNetWeight(rows: [ReconstructedRow], at rowIdx: Int) -> Double? {
        let rowText = normalizeOCR(rows[rowIdx].rawText)
        let keywordPat = #"(?:масса\s*нетто|номинальная\s*масса|вес\s*нетто|масса|объем|net\s*weight|net\s*wt)"#
        guard rowText.range(of: keywordPat, options: .regularExpression) != nil else {
            return nil
        }

        let unitPat = #"(\d+(?:\.\d+)?)\s*(кг|kg|л|l|мл|ml|г|гр|g)(?=$|[^a-zа-я])"#
        if let grams = matchWeightGrams(in: rowText, pattern: unitPat) {
            return grams
        }
        // Check immediate next row if the label header ("Масса нетто:") had no number on the same line
        if rowIdx + 1 < rows.count {
            let nextText = normalizeOCR(rows[rowIdx + 1].rawText)
            if let grams = matchWeightGrams(in: nextText, pattern: unitPat) {
                return grams
            }
        }
        return nil
    }

    private static func matchWeightGrams(in text: String, pattern: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for m in matches where m.numberOfRanges >= 3 {
            let numStr = ns.substring(with: m.range(at: 1))
            let unitStr = ns.substring(with: m.range(at: 2)).lowercased()
            guard var val = Double(numStr), val > 0 else { continue }
            if unitStr == "кг" || unitStr == "kg" || unitStr == "л" || unitStr == "l" {
                val *= 1000.0
            }
            // Reject "100 г" if it comes right after "на 100 г"
            let prefixStart = max(0, m.range.location - 5)
            let preContext = ns.substring(with: NSRange(location: prefixStart, length: m.range.location - prefixStart))
            if abs(val - 100.0) < 0.1 && preContext.range(of: #"(?:на|в|per)\s*$"#, options: .regularExpression) != nil {
                continue
            }
            if val >= 5.0 && val <= 5000.0 {
                return round1(val)
            }
        }
        return nil
    }

    // MARK: - OCR String Normalization

    static func normalizeOCR(_ raw: String) -> String {
        var s = raw
            .lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .replacingOccurrences(of: "\u{00A0}", with: " ")

        // Replace Cyrillic/Latin letter 'о'/'o' used in place of digit '0' next to decimals or units
        s = s.replacingOccurrences(of: #"(?<![а-яa-z0-9])[оo]\s*(?=[.,]\d)"#, with: "0", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?<=\d[.,])[оo]\b"#, with: "0", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?<![а-яa-z0-9])[оo]\s*(?=(?:г|гр|g|мл|ml|ккал|kcal|кдж|kj)\b)"#, with: "0 ", options: .regularExpression)

        // Normalize decimal comma/dot with optional spaces: "12 , 5" -> "12.5"
        s = s.replacingOccurrences(of: #"(\d)\s*[,.]\s*(\d)"#, with: "$1.$2", options: .regularExpression)
        // Join space-separated thousands before kJ (e.g. "1 250 кдж" -> "1250 кдж")
        s = s.replacingOccurrences(of: #"(\d)\s+(\d{3})\s*(?=(?:кдж|kj)\b)"#, with: "$1$2", options: .regularExpression)
        // Fix common OCR glitch "ккап" -> "ккал"
        s = s.replacingOccurrences(of: #"ккап\b"#, with: "ккал", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func regexAllMatches(pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { m -> String? in
            guard m.numberOfRanges >= 2 else { return nil }
            let r = m.range(at: 1)
            guard r.location != NSNotFound else { return nil }
            return ns.substring(with: r)
        }
    }

    private static func round1(_ v: Double) -> Double {
        (v * 10.0).rounded() / 10.0
    }
}
