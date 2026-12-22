import Foundation
import UIKit
import Vision

struct DocumentAIResult {
    var category: String
    var documentType: String
    var letterDateISO: String
    var caseNumber: String
    var confidence: Int
    var reason: String
}

struct DocumentSuggestion {
    let path: String
    let fileName: String
    let isCertain: Bool
}

enum DocumentClassifier {
    static func recognizeText(in images: [UIImage]) -> String {
        images.compactMap { image in
            guard let cgImage = image.cgImage else { return nil }
            var recognizedLines: [String] = []

            // Read the original and an enlarged pass so small Aktenzeichen on
            // later pages are less likely to disappear from the OCR result.
            for sourceImage in [cgImage, enlargedCGImage(from: image)].compactMap({ $0 }) {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = false
                request.minimumTextHeight = 0.002
                request.recognitionLanguages = ["de-DE", "en-US"]
                request.customWords = ["Aktenzeichen", "Amtsgericht", "Familiengericht", "Stellungnahme", "Beschluss", "Verfügung"]
                do {
                    try VNImageRequestHandler(cgImage: sourceImage).perform([request])
                    // Vision's result array can follow column/reading order,
                    // which may place a date from the body before the letterhead.
                    // Sort by page position so header dates are read first.
                    let observations = (request.results ?? []).sorted {
                        if abs($0.boundingBox.midY - $1.boundingBox.midY) > 0.012 {
                            return $0.boundingBox.midY > $1.boundingBox.midY
                        }
                        return $0.boundingBox.minX < $1.boundingBox.minX
                    }
                    for observation in observations {
                        let candidates = observation.topCandidates(3)
                        let line = candidates.first(where: { containsCaseNumber($0.string) })?.string
                            ?? candidates.first?.string
                        if let line, !recognizedLines.contains(line) { recognizedLines.append(line) }
                    }
                } catch {
                    continue
                }
            }
            return recognizedLines.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    static func suggestFolder(for text: String, aiResult: DocumentAIResult? = nil) -> DocumentSuggestion {
        let lower = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        let year = firstMatch(#"\b20\d{2}\b"#, in: text)

        if containsAny(lower, ["dak", "deutsche angestellten krankenkasse"]) && containsAny(lower, ["verhinderungspflege", "pflege"] ) {
            return DocumentSuggestion(path: joined(["Versicherungen", "DAK", "Verhinderungspflege"]), fileName: joined(["DAK", "Verhinderungspflege", year]), isCertain: true)
        }
        if containsAny(lower, ["vodafone"]) && containsAny(lower, ["rechnung", "rechnungsbetrag", "monatlicher preis"]) {
            let contract = firstMatch(#"(?:vertragsnummer|vertrags-nr\.?|kundennummer|kunden-nr\.?)\s*[:#]?\s*([A-Z0-9-]{5,})"#, in: text, capture: 1)
            return DocumentSuggestion(path: joined(["Verträge", "Vodafone", contract.map { "Vertrag \($0)" }, "Rechnungen"]), fileName: joined(["Vodafone", "Rechnung", contract, year]), isCertain: true)
        }
        if containsAny(lower, ["jobcenter"]) && containsAny(lower, ["bescheid", "bewilligung", "ablehnung"]) {
            let kind = lower.contains("ablehnung") ? "Ablehnungsbescheid" : (lower.contains("bewilligung") ? "Bewilligungsbescheid" : "Bescheid")
            return DocumentSuggestion(path: joined(["Behörden", "Jobcenter", "Bescheide"]), fileName: joined(["Jobcenter", kind, year]), isCertain: true)
        }
        if containsAny(lower, ["radiologie"]) && containsAny(lower, ["mrt", "magnetresonanztomographie", "magnetresonanz"]) {
            return DocumentSuggestion(path: joined(["Gesundheit", "Radiologie", "MRT"]), fileName: joined(["Radiologie", "MRT", year]), isCertain: true)
        }

        if let aiResult, aiResult.category.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "gericht",
           aiResult.confidence >= 60 {
            var kind = isCoverLetterForStatement(in: lower) ? "Begleitschreiben" : normalizedCourtKind(aiResult.documentType)
            if kind == "Stellungnahme" && !containsSubstantiveStatement(in: lower) {
                kind = "Gerichtsschreiben"
            }
            let aiCaseNumber = normalizedAICaseNumber(aiResult.caseNumber) ?? extractCaseNumber(in: text)
            let date = filenameDate(normalizedAIDate(aiResult.letterDateISO) ?? documentDate(in: text))
            let fileBase = [date, kind].compactMap { $0 }.joined(separator: "_")
            let courtPath = aiCaseNumber.map { joined(["Gericht", $0.replacingOccurrences(of: "/", with: "-")]) } ?? "Gericht"
            return DocumentSuggestion(path: courtPath, fileName: fileBase, isCertain: aiResult.confidence >= 80 && aiCaseNumber != nil)
        }

        if let caseNumber = extractCaseNumber(in: text) {
            // Court records belong directly in the case folder. Document types
            // such as Beschlüsse must not create another level underneath it.
            let kind = courtDocumentKind(in: lower)
            let safeCaseNumber = caseNumber.replacingOccurrences(of: "/", with: "-")
            // A slash is part of German docket notation (16 F 143/26), not
            // a folder separator. Store it as a hyphen in the folder name.
            let name = nameWithDocumentDate(kind, from: text)
            return DocumentSuggestion(path: joined(["Gericht", safeCaseNumber]), fileName: name, isCertain: true)
        }
        if containsAny(lower, ["gericht", "amtsgericht", "familiengericht", "landgericht", "stellungnahme", "beschluss"]) {
            return DocumentSuggestion(path: "Gericht", fileName: nameWithDocumentDate(courtDocumentKind(in: lower), from: text), isCertain: false)
        }
        return DocumentSuggestion(path: "", fileName: nameWithDocumentDate(firstUsefulLine(in: text) ?? "Dokument", from: text), isCertain: false)
    }

    private static func normalizedCourtKind(_ value: String) -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        switch normalized {
        case "begleitschreiben", "anschreiben", "anlagenübersendung", "anlagenuebersendung": return "Begleitschreiben"
        case "beschluss": return "Beschluss"
        case "ladung": return "Ladung"
        case "antrag": return "Antrag"
        case "stellungnahme": return "Stellungnahme"
        case "protokoll": return "Protokoll"
        case "verfuegung": return "Verfügung"
        case "mitteilung": return "Mitteilung"
        default: return "Gerichtsschreiben"
        }
    }

    private static func normalizedAICaseNumber(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48,
              trimmed.range(of: #"^[0-9]{1,2}\s*[A-Za-z]\s*[0-9]{1,5}(?:\s*[-/]\s*[0-9]{2,4})?$"#, options: .regularExpression) != nil else { return nil }
        return trimmed.replacingOccurrences(of: #"\s*[-/]\s*"#, with: "/", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private static func normalizedAIDate(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^20\d{2}-[01]\d-[0-3]\d$"#, options: .regularExpression) != nil else { return nil }
        let pieces = trimmed.split(separator: "-").compactMap { Int($0) }
        guard pieces.count == 3, validDate(year: pieces[0], month: pieces[1], day: pieces[2]) else { return nil }
        return trimmed
    }

    private static func courtDocumentKind(in lowerText: String) -> String {
        if isCoverLetterForStatement(in: lowerText) {
            return "Begleitschreiben"
        }
        if [
            "erhalten sie die anlage zur stellungnahme",
            "erhalten sie anliegend die stellungnahme",
            "anbei erhalten sie die stellungnahme",
            "anbei übersenden wir ihnen die stellungnahme",
            "anliegend übersenden wir ihnen die stellungnahme",
            "übersenden wir ihnen als anlage zur stellungnahme"
        ].contains(where: lowerText.contains) {
            return "Begleitschreiben"
        }

        for (marker, title) in [("beschluss", "Beschluss"), ("ladung", "Ladung"), ("antrag", "Antrag"), ("protokoll", "Protokoll"), ("verfügung", "Verfügung"), ("verfuegung", "Verfügung")] {
            if lowerText.contains(marker) { return title }
        }
        if containsSubstantiveStatement(in: lowerText) { return "Stellungnahme" }
        return "Gerichtsschreiben"
    }

    private static func isCoverLetterForStatement(in lowerText: String) -> Bool {
        if lowerText.range(of: #"\banlage(?:n)?\s+(?:zur|zu\s+der)\s+stellungnahme\b"#, options: .regularExpression) != nil {
            return true
        }
        let mentionsStatementAndAttachment = lowerText.contains("anlage") && lowerText.contains("stellungnahme")
        let usesCoverLetterLanguage = containsAny(lowerText, ["erhalten sie", "anbei", "anliegend", "übersenden wir", "uebersenden wir", "beigefügt", "beigefuegt"])
        return mentionsStatementAndAttachment && usesCoverLetterLanguage
    }

    private static func containsSubstantiveStatement(in lowerText: String) -> Bool {
        containsAny(lowerText, [
            "hiermit nehme ich stellung", "hiermit nehmen wir stellung",
            "nehme ich in der sache stellung", "nehmen wir in der sache stellung",
            "wir nehmen stellung", "ich nehme stellung", "wir erwidern",
            "hierzu äußere ich mich", "hierzu aeussere ich mich",
            "hierzu äußern wir uns", "hierzu aeussern wir uns"
        ])
    }

    private static func nameWithDocumentDate(_ name: String, from text: String) -> String {
        guard let date = filenameDate(documentDate(in: text)) else { return name }
        return "\(date)_\(name)"
    }

    private static func filenameDate(_ isoDate: String?) -> String? {
        guard let isoDate else { return nil }
        let pieces = isoDate.split(separator: "-")
        guard pieces.count == 3 else { return nil }
        return "\(pieces[2]).\(pieces[1]).\(pieces[0])"
    }

    private static func documentDate(in text: String) -> String? {
        let germanPattern = #"\b([0-3]?\d)\s*[\s./-]\s*([01]?\d)\s*[\s./-]\s*(20\d{2}|\d{2})\b"#
        let isoPattern = #"\b(20\d{2})\s*[\s./-]\s*([01]?\d)\s*[\s./-]\s*([0-3]?\d)\b"#
        var candidates: [(value: String, rank: Int, line: Int)] = []

        for (lineIndex, line) in text.split(whereSeparator: \.isNewline).enumerated() {
            let source = String(line)
            // Text arrives in visual top-to-bottom order. Prefer dates near
            // the top of the page, where the sender normally prints the date
            // of the current letter. A body citation may also say "Datum".
            let rank = lineIndex < 12 ? 0 : 1

            if let date = firstValidDate(in: source, pattern: germanPattern, dayCapture: 1, monthCapture: 2, yearCapture: 3) {
                candidates.append((date, rank, lineIndex))
            }
            if let date = firstValidDate(in: source, pattern: isoPattern, dayCapture: 3, monthCapture: 2, yearCapture: 1) {
                candidates.append((date, rank, lineIndex))
            }
        }

        return candidates.sorted {
            $0.rank == $1.rank ? $0.line < $1.line : $0.rank < $1.rank
        }.first?.value
    }

    private static func firstValidDate(in text: String, pattern: String, dayCapture: Int, monthCapture: Int, yearCapture: Int) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let dayRange = Range(match.range(at: dayCapture), in: text),
                  let monthRange = Range(match.range(at: monthCapture), in: text),
                  let yearRange = Range(match.range(at: yearCapture), in: text),
                  let day = Int(text[dayRange]), let month = Int(text[monthRange]), let rawYear = Int(text[yearRange]) else { continue }
            let year = rawYear < 100 ? 2000 + rawYear : rawYear
            if validDate(year: year, month: month, day: day) {
                return String(format: "%04d-%02d-%02d", year, month, day)
            }
        }
        return nil
    }

    private static func validDate(year: Int, month: Int, day: Int) -> Bool {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.year = year
        components.month = month
        components.day = day
        return components.date != nil
    }

    private static func enlargedCGImage(from image: UIImage) -> CGImage? {
        guard let source = image.cgImage else { return nil }
        let pixelImage = UIImage(cgImage: source, scale: 1, orientation: image.imageOrientation)
        let size = CGSize(width: pixelImage.size.width * 1.5, height: pixelImage.size.height * 1.5)
        guard size.width > 0, size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            pixelImage.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    private static func containsCaseNumber(_ text: String) -> Bool {
        extractCaseNumber(in: text) != nil
    }

    private static func extractCaseNumber(in text: String) -> String? {
        let patterns = [
            #"(?i)\b([0-9Il]{1,2})\s*([A-Z])\s*([0-9IlO]{1,5})\s*([-/])\s*([0-9IlO]{2,4})\b"#,
            #"(?i)\b([0-9Il]{1,2})\s*([A-Z])\s*([0-9IlO]{1,5})\s+([0-9IlO]{2,4})\b"#,
            #"(?i)\b([0-9Il]{1,2})\s*([A-Z])\s*([0-9IlO]{1,5})\b"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let firstRange = Range(match.range(at: 1), in: text),
                  let letterRange = Range(match.range(at: 2), in: text),
                  let numberRange = Range(match.range(at: 3), in: text) else { continue }
            let firstNumber = normalizeOCRDigits(String(text[firstRange]))
            let letter = String(text[letterRange]).uppercased()
            let mainNumber = normalizeOCRDigits(String(text[numberRange]))
            if match.numberOfRanges >= 6,
               match.range(at: 4).location != NSNotFound,
               match.range(at: 5).location != NSNotFound,
               let separatorRange = Range(match.range(at: 4), in: text),
               let yearRange = Range(match.range(at: 5), in: text) {
                let separator = String(text[separatorRange])
                let year = normalizeOCRDigits(String(text[yearRange]))
                return "\(firstNumber) \(letter) \(mainNumber)\(separator)\(year)"
            }
            if match.numberOfRanges >= 5,
               match.range(at: 4).location != NSNotFound,
               let yearRange = Range(match.range(at: 4), in: text) {
                return "\(firstNumber) \(letter) \(mainNumber)-\(normalizeOCRDigits(String(text[yearRange])))"
            }
            return "\(firstNumber) \(letter) \(mainNumber)"
        }
        return nil
    }

    private static func normalizeOCRDigits(_ value: String) -> String {
        value.replacingOccurrences(of: "I", with: "1", options: .caseInsensitive)
            .replacingOccurrences(of: "l", with: "1", options: .caseInsensitive)
            .replacingOccurrences(of: "O", with: "0", options: .caseInsensitive)
    }

    private static func firstUsefulLine(in text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.count >= 4 }
            .map { String($0.prefix(60)) }
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains(where: text.contains)
    }

    private static func firstMatch(_ pattern: String, in text: String, capture: Int = 0) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              capture < match.numberOfRanges,
              let range = Range(match.range(at: capture), in: text) else { return nil }
        return String(text[range])
    }

    private static func joined(_ parts: [String?]) -> String {
        parts.compactMap { $0 }.joined(separator: "/")
    }
}
