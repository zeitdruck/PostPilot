import SwiftUI
import UniformTypeIdentifiers
import UIKit

private struct PendingDocument: Identifiable {
    let id = UUID()
    let data: Data
    let fileName: String
    let recognizedText: String
    let suggestedPath: String
    let isCertain: Bool
    let aiChecked: Bool
    let aiDocumentType: String
    let aiReason: String
    let aiStatus: String
}

private enum ContentSheet: Identifiable {
    case capture(CaptureKind)
    case review(PendingDocument)

    var id: String {
        switch self {
        case .capture(let kind): "capture-\(kind.rawValue)"
        case .review(let document): "review-\(document.id.uuidString)"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var folders: FolderStore
    @EnvironmentObject private var chatgpt: ChatGPTService
    @State private var pathInput = "Versicherungen/DAK/Verhinderungspflege/2026"
    @State private var isCertain = true
    @State private var plan: FolderPlan?
    @State private var showSettings = false
    @State private var showFolderPicker = false
    @State private var activeSheet: ContentSheet?
    @State private var isAnalyzingDocument = false

    var body: some View {
        NavigationStack {
            List {
                Section("Dokument aufnehmen") {
                    if isAnalyzingDocument {
                        HStack {
                            ProgressView()
                            Text("KI prüft Briefdatum, Aktenzeichen und Dokumentart …")
                                .font(.footnote)
                        }
                    }
                    Button {
                        activeSheet = .capture(.scan)
                    } label: {
                        Label("Dokument scannen", systemImage: "doc.viewfinder")
                    }
                    Button {
                        activeSheet = .capture(.photo)
                    } label: {
                        Label("Foto aufnehmen", systemImage: "camera")
                    }
                    Text("Nach dem Scan schlägt PostPilot anhand des erkannten Textes einen Ablageort vor. Du kannst einen vorhandenen Ordner wählen oder einen neuen Pfad festlegen.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("Freigegebener Hauptordner") {
                    Label(folders.rootName, systemImage: "folder.fill")
                    Button("Übergeordneten Ordner in Dateien auswählen") { showFolderPicker = true }
                    Text("PostPilot erstellt seine Ordnerstruktur innerhalb dieses Ordners im Unterordner „PostPilot“.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("Ordnerpfad vorschlagen") {
                    TextField("z. B. Versicherungen/DAK/2026", text: $pathInput, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("Zuordnung ist eindeutig", isOn: $isCertain)
                    Button("Pfad prüfen") { checkPath() }
                }

                if let plan {
                    Section("Vorgeschlagener Pfad") {
                        Label("\(folders.rootName)/\(plan.path)", systemImage: "folder")
                        if plan.wasUncertain {
                            Label("Ähnliche Ordner gefunden oder Zuordnung unsicher. Bitte Schreibweise prüfen.", systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                        if plan.missingComponents.isEmpty {
                            Text("Alle Ordner sind bereits vorhanden.").font(.footnote).foregroundStyle(.secondary)
                        } else {
                            Text("Neu: \(plan.missingComponents.joined(separator: " / "))")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button(action: createPlan) {
                                Label(shouldConfirm ? "Pfad erstellen" : "Pfad automatisch erstellen", systemImage: "folder.badge.plus")
                            }
                            .disabled(folders.mode == .existingOnly)
                            if folders.mode == .existingOnly {
                                Text("Ändere die Betriebsart in den Einstellungen, um neue Ordner anzulegen.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Vorhandene Ordner") {
                    let roots = folders.children()
                    if roots.isEmpty { Text("Noch keine Unterordner").foregroundStyle(.secondary) }
                    ForEach(roots, id: \.self) { name in
                        NavigationLink {
                            FolderContentsView(name: name)
                        } label: {
                            Label(name, systemImage: "folder")
                        }
                    }
                }

                Section {
                    NavigationLink {
                        CreatedFolderLogView()
                    } label: {
                        Label("Protokoll neu erstellter Ordner", systemImage: "clock")
                    }
                }
            }
            .navigationTitle("PostPilot")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("Einstellungen") } }
            .sheet(isPresented: $showSettings) { SettingsView().environmentObject(folders) }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .capture(let kind):
                    DocumentCapture(kind: kind, onImages: { images in
                        Task { await makePendingDocument(images, kind: kind) }
                    }, onCancel: {
                        activeSheet = nil
                    }, onError: { error in
                        activeSheet = nil
                        folders.report(error)
                    })
                    .ignoresSafeArea()
                case .review(let document):
                    DocumentReviewView(document: document).environmentObject(folders)
                }
            }
            .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first { folders.selectRoot(url) }
                if case .failure(let error) = result { folders.report("Der Hauptordner konnte nicht geöffnet werden: \(error.localizedDescription)") }
            }
            .alert("Ordnerablage", isPresented: Binding(get: { folders.message != nil }, set: { if !$0 { folders.clearMessage() } })) {
                Button("OK") { folders.clearMessage() }
            } message: { Text(folders.message ?? "") }
        }
    }

    private var shouldConfirm: Bool { folders.mode == .confirmNew || plan?.wasUncertain == true || !isCertain }
    private func checkPath() {
        guard let proposed = folders.plan(pathInput, isCertain: isCertain) else { plan = nil; return }
        plan = proposed
        if folders.mode == .automaticWhenCertain && isCertain && !proposed.wasUncertain && !proposed.missingComponents.isEmpty {
            _ = folders.apply(proposed, isCertain: true)
        }
    }
    private func createPlan() {
        guard let plan else { return }
        _ = folders.apply(plan, isCertain: isCertain, confirmed: true)
    }

    @MainActor
    private func makePendingDocument(_ images: [UIImage], kind: CaptureKind) async {
        guard !images.isEmpty else {
            activeSheet = nil
            folders.report("Es wurde kein Bild aufgenommen.")
            return
        }
        isAnalyzingDocument = true
        defer { isAnalyzingDocument = false }
        let text = DocumentClassifier.recognizeText(in: images)
        let aiResult: DocumentAIResult?
        let aiStatus: String
        let analysis = await chatgpt.analyze(text)
        aiResult = analysis.result
        aiStatus = analysis.status
        let suggestion = DocumentClassifier.suggestFolder(for: text, aiResult: aiResult)
        let suggestedPath = suggestion.path == "Gericht"
            ? (folders.suggestedCourtPath ?? suggestion.path)
            : suggestion.path
        let data: Data?
        let fileName: String
        if kind == .scan {
            data = makePDF(images)
            fileName = "\(suggestion.fileName).pdf"
        } else {
            data = images[0].jpegData(compressionQuality: 0.92)
            fileName = "\(suggestion.fileName).jpg"
        }
        guard let data else {
            activeSheet = nil
            folders.report("Das aufgenommene Dokument konnte nicht vorbereitet werden.")
            return
        }
        activeSheet = .review(PendingDocument(data: data, fileName: fileName, recognizedText: text, suggestedPath: suggestedPath, isCertain: suggestion.isCertain, aiChecked: aiResult != nil, aiDocumentType: aiResult?.documentType ?? "", aiReason: aiResult?.reason ?? "", aiStatus: aiStatus))
    }

    private func makePDF(_ images: [UIImage]) -> Data {
        let pageBounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        return UIGraphicsPDFRenderer(bounds: pageBounds).pdfData { renderer in
            for image in images {
                renderer.beginPage()
                let scale = min(pageBounds.width / image.size.width, pageBounds.height / image.size.height)
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                let rect = CGRect(x: (pageBounds.width - size.width) / 2, y: (pageBounds.height - size.height) / 2, width: size.width, height: size.height)
                image.draw(in: rect)
            }
        }
    }
}

private struct DocumentReviewView: View {
    @EnvironmentObject private var folders: FolderStore
    @Environment(\.dismiss) private var dismiss
    let document: PendingDocument
    @State private var destinationPath: String
    @State private var fileName: String
    @State private var isCertain: Bool
    @State private var choosingFolder = false

    init(document: PendingDocument) {
        self.document = document
        _destinationPath = State(initialValue: document.suggestedPath)
        _fileName = State(initialValue: document.fileName)
        _isCertain = State(initialValue: document.isCertain)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Erkannter Inhalt") {
                    Text(document.recognizedText.isEmpty ? "Kein Text erkannt. Du kannst trotzdem einen Zielordner festlegen." : String(document.recognizedText.prefix(900)))
                        .font(.footnote)
                        .foregroundStyle(document.recognizedText.isEmpty ? .secondary : .primary)
                    Label(document.aiChecked
                          ? "KI hat Briefdatum, Aktenzeichen und Dokumentart geprüft. Bitte Vorschlag kontrollieren."
                          : document.aiStatus,
                          systemImage: document.aiChecked ? "sparkles" : "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(document.aiChecked ? Color.secondary : Color.orange)
                    if document.aiChecked {
                        Text("Art des Schreibens: \(document.aiDocumentType)")
                            .font(.footnote.weight(.medium))
                        if !document.aiReason.isEmpty {
                            Text(document.aiReason).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Zielordner") {
                    TextField("Ordnerpfad, z. B. Verträge/Vodafone/Rechnungen/2026", text: $destinationPath, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Vorhandenen Ordner auswählen") { choosingFolder = true }
                    Toggle("Zuordnung ist eindeutig", isOn: $isCertain)
                    if destinationPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Label("Das Dokument wird direkt im Hauptordner abgelegt.", systemImage: "folder")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Label("\(folders.rootName)/\(destinationPath)", systemImage: "folder")
                            .font(.footnote)
                    }
                }

                Section("Dateiname") {
                    TextField("Dateiname", text: $fileName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    Button {
                        saveDocument()
                    } label: {
                        Label("Dokument ablegen", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .font(.headline)
                } footer: {
                    Text(folders.mode == .existingOnly
                         ? "In der aktuellen Betriebsart werden nur vorhandene Ordner verwendet."
                         : "Fehlende Unterordner werden nach deiner Bestätigung angelegt.")
                }
            }
            .navigationTitle("Ablage prüfen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } } }
            .sheet(isPresented: $choosingFolder) {
                FolderSelectionView(path: "") { selectedPath in
                    destinationPath = selectedPath
                    isCertain = true
                    choosingFolder = false
                }
                .environmentObject(folders)
            }
        }
    }

    private func saveDocument() {
        let cleanPath = destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
        var finalPath = ""
        if !cleanPath.isEmpty {
            guard let plan = folders.plan(cleanPath, isCertain: isCertain) else { return }
            if !plan.missingComponents.isEmpty {
                guard folders.mode != .existingOnly else {
                    folders.report("Der Zielordner ist noch nicht vorhanden. Wähle einen vorhandenen Ordner oder ändere die Betriebsart in den Einstellungen.")
                    return
                }
                guard folders.apply(plan, isCertain: isCertain, confirmed: true) else { return }
            }
            finalPath = plan.path
        }

        do {
            _ = try folders.saveDocument(document.data, fileName: fileName, in: finalPath)
            dismiss()
        } catch {
            folders.report("Das Dokument konnte nicht gespeichert werden: \(error.localizedDescription)")
        }
    }
}

private struct FolderSelectionView: View {
    @EnvironmentObject private var folders: FolderStore
    @Environment(\.dismiss) private var dismiss
    let path: String
    let onSelect: (String) -> Void

    var body: some View {
        NavigationStack {
            List {
                Button {
                    onSelect(path)
                    dismiss()
                } label: {
                    Label(path.isEmpty ? "Hauptordner auswählen" : "Diesen Ordner auswählen", systemImage: "checkmark.circle")
                }
                ForEach(folders.children(of: path), id: \.self) { name in
                    let childPath = path.isEmpty ? name : path + "/" + name
                    NavigationLink {
                        FolderSelectionView(path: childPath, onSelect: onSelect)
                            .environmentObject(folders)
                    } label: {
                        Label(name, systemImage: "folder")
                    }
                }
            }
            .navigationTitle(path.split(separator: "/").last.map(String.init) ?? folders.rootName)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } } }
        }
    }
}

private struct FolderContentsView: View {
    @EnvironmentObject private var folders: FolderStore
    let name: String
    var body: some View {
        List {
            let children = folders.children(of: name)
            if children.isEmpty { Text("Keine Unterordner").foregroundStyle(.secondary) }
            ForEach(children, id: \.self) { child in
                NavigationLink {
                    FolderContentsView(name: name + "/" + child)
                } label: { Label(child, systemImage: "folder") }
            }
        }
        .navigationTitle(name.split(separator: "/").last.map(String.init) ?? name)
    }
}

private struct SettingsView: View {
    @EnvironmentObject private var folders: FolderStore
    @EnvironmentObject private var chatgpt: ChatGPTService
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("Betriebsart") {
                    ForEach(FolderMode.allCases) { mode in
                        Button { folders.mode = mode } label: {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(mode.title).foregroundStyle(.primary)
                                    Text(mode.detail).font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if folders.mode == mode { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint) }
                            }.padding(.vertical, 4)
                        }.buttonStyle(.plain)
                    }
                }
                Section("Hinweis") {
                    Text("Standardmäßig werden neue Unterordner erst nach deiner Bestätigung erstellt. Ähnliche vorhandene Ordner und ihre Schreibweise werden bevorzugt.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("ChatGPT-Abo für KI-Prüfung") {
                    Label(chatgpt.status, systemImage: chatgpt.isConnected ? "checkmark.circle.fill" : "person.crop.circle")
                        .font(.footnote)
                    if chatgpt.isConnected {
                        Button("Von ChatGPT abmelden", role: .destructive) { chatgpt.signOut() }
                    } else {
                        Button {
                            Task { await chatgpt.signIn() }
                        } label: {
                            Label("Continue with ChatGPT", systemImage: "sparkles")
                        }
                        Text("Nach deiner Freigabe kann PostPilot dein ChatGPT-Abo für die Dokumentprüfung verwenden. Der erkannte Brieftext wird an OpenAI gesendet; die Anfrage wird ohne Responses-Speicherung gestellt.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Einstellungen")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } } }
            .sheet(item: $chatgpt.authRequest, onDismiss: { chatgpt.cancelSignIn() }) { request in
                chatgpt.signInSheet(for: request)
            }
        }
    }
}

private struct CreatedFolderLogView: View {
    @EnvironmentObject private var folders: FolderStore
    var body: some View {
        List {
            if folders.createdFolders.isEmpty {
                ContentUnavailableView("Noch keine Einträge", systemImage: "clock", description: Text("Hier erscheinen neu erstellte Ordner."))
            } else {
                ForEach(folders.createdFolders) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.path)
                        Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Ordnerprotokoll")
    }
}
