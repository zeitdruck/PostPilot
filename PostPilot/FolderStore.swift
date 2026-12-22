import Foundation
import Combine

enum FolderMode: String, CaseIterable, Identifiable {
    case existingOnly
    case confirmNew
    case automaticWhenCertain

    var id: String { rawValue }

    var title: String {
        switch self {
        case .existingOnly: "Nur vorhandene Ordner verwenden"
        case .confirmNew: "Neue Unterordner nach Bestätigung erstellen"
        case .automaticWhenCertain: "Bei eindeutiger Zuordnung automatisch erstellen"
        }
    }

    var detail: String {
        switch self {
        case .existingOnly: "Fehlende Ordner werden angezeigt, aber nicht angelegt."
        case .confirmNew: "Neue Ordner werden erst nach deiner Bestätigung angelegt."
        case .automaticWhenCertain: "Bei sicherer Zuordnung werden fehlende Ordner angelegt."
        }
    }
}

struct CreatedFolder: Identifiable, Codable {
    var id = UUID()
    let path: String
    let createdAt: Date
}

struct FolderPlan {
    let path: String
    let missingComponents: [String]
    let wasUncertain: Bool
}

@MainActor
final class FolderStore: ObservableObject {
    @Published var mode: FolderMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "folderMode") }
    }
    @Published private(set) var createdFolders: [CreatedFolder] = []
    @Published private(set) var message: String?

    private let fileManager = FileManager.default
    @Published private(set) var rootName = "Pascal Brüster/PostPilot"
    private var rootURL: URL
    private var hasScopedAccess = false
    private var recentCourtPath: String? {
        get { UserDefaults.standard.string(forKey: "recentCourtPath") }
        set { UserDefaults.standard.set(newValue, forKey: "recentCourtPath") }
    }

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let parentURL = documents.appendingPathComponent("Pascal Brüster", isDirectory: true)
        rootURL = Self.postPilotFolder(inside: parentURL)
        let savedMode = UserDefaults.standard.string(forKey: "folderMode").flatMap(FolderMode.init(rawValue:))
        mode = savedMode ?? .confirmNew
        createdFolders = (try? JSONDecoder().decode([CreatedFolder].self, from: UserDefaults.standard.data(forKey: "createdFolders") ?? Data())) ?? []
        if let bookmark = UserDefaults.standard.data(forKey: "folderRootBookmark"),
           let restored = Self.resolveBookmark(bookmark),
           restored.startAccessingSecurityScopedResource() {
            rootURL = Self.postPilotFolder(inside: restored)
            rootName = Self.displayName(for: restored)
            hasScopedAccess = true
        }
        try? fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    func selectRoot(_ url: URL) {
        let startedAccess = url.startAccessingSecurityScopedResource()
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            let appRoot = Self.postPilotFolder(inside: url)
            try fileManager.createDirectory(at: appRoot, withIntermediateDirectories: true)
            if hasScopedAccess { rootURL.stopAccessingSecurityScopedResource() }
            rootURL = appRoot
            rootName = Self.displayName(for: url)
            hasScopedAccess = startedAccess
            UserDefaults.standard.set(bookmark, forKey: "folderRootBookmark")
            message = "PostPilot-Hauptordner ausgewählt: \(rootName)"
        } catch {
            if startedAccess { url.stopAccessingSecurityScopedResource() }
            message = "Der PostPilot-Ordner konnte nicht erstellt werden: \(error.localizedDescription)"
        }
    }

    private static func postPilotFolder(inside parent: URL) -> URL {
        parent.lastPathComponent.caseInsensitiveCompare("PostPilot") == .orderedSame
            ? parent
            : parent.appendingPathComponent("PostPilot", isDirectory: true)
    }

    private static func displayName(for parent: URL) -> String {
        parent.lastPathComponent.caseInsensitiveCompare("PostPilot") == .orderedSame
            ? "PostPilot"
            : "\(parent.lastPathComponent)/PostPilot"
    }

    func children(of relativePath: String = "") -> [String] {
        let url = url(for: relativePath)
        return (try? fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]))?
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            ?? []
    }

    var suggestedCourtPath: String? {
        if let recentCourtPath,
           recentCourtPath.hasPrefix("Gericht/"),
           fileManager.fileExists(atPath: url(for: recentCourtPath).path) {
            return recentCourtPath
        }

        let candidates = caseFolderPaths(under: "Gericht", depth: 0)
        return candidates.count == 1 ? candidates.first : nil
    }

    func plan(_ rawPath: String, isCertain: Bool) -> FolderPlan? {
        let rawComponents = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !rawComponents.contains(".") && !rawComponents.contains("..") else {
            message = "Der Pfad darf nicht mit . oder .. aus dem freigegebenen Hauptordner herausführen."
            return nil
        }
        let components = rawComponents.filter { !$0.isEmpty }
        guard !components.isEmpty, components.allSatisfy({ !safeName($0).isEmpty }) else { message = "Gib einen gültigen Unterordnerpfad ein."; return nil }

        var accepted: [String] = []
        var missing: [String] = []
        var uncertain = false
        for component in components {
            if !missing.isEmpty {
                missing.append(safeName(component))
                continue
            }
            let siblings = children(of: accepted.joined(separator: "/"))
            if let match = bestMatch(for: component, among: siblings) {
                accepted.append(match.name)
                uncertain = uncertain || match.similar
            } else {
                missing.append(safeName(component))
            }
        }

        return FolderPlan(path: (accepted + missing).joined(separator: "/"), missingComponents: missing, wasUncertain: uncertain || !isCertain)
    }

    @discardableResult
    func apply(_ plan: FolderPlan, isCertain: Bool, confirmed: Bool = false) -> Bool {
        guard !plan.missingComponents.isEmpty else { message = "Der Ordnerpfad ist bereits vorhanden."; return true }
        guard mode != .existingOnly else { message = "In dieser Betriebsart werden keine neuen Ordner angelegt."; return false }
        let canAutoCreate = mode == .automaticWhenCertain && isCertain && !plan.wasUncertain
        guard canAutoCreate || confirmed else { message = "Bitte bestätige den vorgeschlagenen Ordnerpfad."; return false }

        let pathComponents = plan.path.split(separator: "/").map(String.init)
        guard !pathComponents.isEmpty && pathComponents.allSatisfy({ $0 != "." && $0 != ".." }) else {
            message = "Der neue Ordnerpfad ist ungültig."
            return false
        }
        do {
            // The user may have deleted the app-owned PostPilot directory in
            // Files since the bookmark was selected. Recreate that root before
            // adding any child folders, otherwise the first child has no parent.
            try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
            var path = ""
            for component in plan.path.split(separator: "/").map(String.init) {
                path = path.isEmpty ? component : path + "/" + component
                let folderURL = url(for: path)
                if !fileManager.fileExists(atPath: folderURL.path) {
                    try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: false)
                    createdFolders.insert(CreatedFolder(path: rootName + "/" + path, createdAt: Date()), at: 0)
                }
            }
            persistLog()
            message = "Ordnerpfad erstellt: \(rootName)/\(plan.path)"
            return true
        } catch {
            message = "Der Ordner konnte nicht erstellt werden: \(error.localizedDescription)"
            return false
        }
    }

    func clearMessage() { message = nil }
    func report(_ text: String) { message = text }

    func saveDocument(_ data: Data, fileName: String, in relativePath: String) throws -> URL {
        // Keep saving resilient if the app root was removed after the scan.
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let components = relativePath.split(separator: "/").map(String.init)
        guard components.allSatisfy({ $0 != "." && $0 != ".." && !$0.isEmpty }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let destination = components.reduce(rootURL) { $0.appendingPathComponent($1, isDirectory: true) }.standardizedFileURL
        guard fileManager.fileExists(atPath: destination.path) else {
            throw CocoaError(.fileNoSuchFile)
        }

        let safeName = fileName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = safeName.isEmpty ? "Dokument" : safeName
        var target = destination.appendingPathComponent(base)
        if fileManager.fileExists(atPath: target.path) {
            let ext = target.pathExtension
            let stem = target.deletingPathExtension().lastPathComponent
            var number = 2
            repeat {
                target = destination.appendingPathComponent("\(stem) (\(number))").appendingPathExtension(ext)
                number += 1
            } while fileManager.fileExists(atPath: target.path)
        }
        try data.write(to: target, options: .atomic)
        let pathComponents = relativePath.split(separator: "/").map(String.init)
        if pathComponents.first == "Gericht",
           let caseIndex = pathComponents.firstIndex(where: isCaseFolderName) {
            recentCourtPath = pathComponents.prefix(through: caseIndex).joined(separator: "/")
        }
        message = "Dokument gespeichert: \(rootName)/\(relativePath.isEmpty ? "" : relativePath + "/")\(target.lastPathComponent)"
        return target
    }

    private func url(for relativePath: String) -> URL {
        relativePath.split(separator: "/").reduce(rootURL) { $0.appendingPathComponent(String($1), isDirectory: true) }
    }

    private func safeName(_ input: String) -> String {
        input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ":", with: "-")
    }

    private func caseFolderPaths(under parent: String, depth: Int) -> [String] {
        guard depth <= 4 else { return [] }
        return children(of: parent).flatMap { child -> [String] in
            let path = parent + "/" + child
            if isCaseFolderName(child) { return [path] }
            return caseFolderPaths(under: path, depth: depth + 1)
        }
    }

    private func isCaseFolderName(_ name: String) -> Bool {
        name.range(of: #"^\s*\d{1,2}\s*[A-Z]\s*\d+(?:\s*[-/]\s*\d{2,4})?\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func bestMatch(for candidate: String, among names: [String]) -> (name: String, similar: Bool)? {
        let normalized = normalize(candidate)
        if let exact = names.first(where: { normalize($0) == normalized }) { return (exact, false) }

        // Court documents can include the year suffix in the OCR result (for
        // example "16 F 143-20") while the existing case folder is named
        // "16 F 143". Reuse that folder when it exists; preserve a full exact
        // docket match above when the user has made a separate folder for it.
        if let match = candidate.range(of: #"^\s*(\d{1,2}\s*[A-Z]\s*\d+)\s*[-/]\s*\d{2,4}\s*$"#, options: [.regularExpression, .caseInsensitive]) {
            let docket = String(candidate[match])
            if let range = docket.range(of: #"^\s*(\d{1,2}\s*[A-Z]\s*\d+)"#, options: [.regularExpression, .caseInsensitive]) {
                let baseNumber = normalize(String(docket[range]))
                if let existing = names.first(where: { normalize($0) == baseNumber }) {
                    return (existing, false)
                }
            }
        }

        let ranked = names.map { ($0, similarity(normalized, normalize($0))) }.sorted { $0.1 > $1.1 }
        guard let best = ranked.first, best.1 >= 0.82 else { return nil }
        return (best.0, true)
    }

    private func normalize(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .filter { $0.isLetter || $0.isNumber }
    }

    private func similarity(_ lhs: String, _ rhs: String) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let a = Array(lhs), b = Array(rhs)
        var row = Array(0...b.count)
        for i in 1...a.count {
            var next = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                next[j] = min(row[j] + 1, next[j - 1] + 1, row[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            row = next
        }
        return 1 - Double(row[b.count]) / Double(max(a.count, b.count))
    }

    private func persistLog() {
        if let data = try? JSONEncoder().encode(createdFolders) { UserDefaults.standard.set(data, forKey: "createdFolders") }
    }

    private static func resolveBookmark(_ data: Data) -> URL? {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &isStale), !isStale else { return nil }
        return url
    }
}
