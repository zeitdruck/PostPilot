import Foundation
import Network
import SafariServices
import Security
import SwiftUI
import CryptoKit

struct ChatGPTAuthRequest: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ChatGPTCredentials: Codable {
    var clientID: String
    var accessToken: String
    var refreshToken: String
    var idToken: String
    var email: String
    var subject: String
    var expiresAt: Date
}

@MainActor
final class ChatGPTService: ObservableObject {
    @Published var authRequest: ChatGPTAuthRequest?
    @Published private(set) var isConnected = false
    @Published private(set) var status = "Noch nicht mit ChatGPT verbunden."

    private let queue = DispatchQueue(label: "de.postpilot.chatgpt.loopback")
    private var listener: NWListener?
    private var callbackContinuation: CheckedContinuation<URL, Error>?
    private var credentials: ChatGPTCredentials?
    private let keychainService = "de.postpilot.chatgpt-plan"
    private let keychainAccount = "credentials"
    private let resource = "https://api.openai.com/v1"

    init() {
        credentials = loadCredentials()
        isConnected = credentials != nil
        if let email = credentials?.email, !email.isEmpty {
            status = "Mit ChatGPT verbunden als \(email)."
        }
    }

    func signIn() async {
        status = "ChatGPT-Anmeldung wird vorbereitet …"
        do {
            let hostID = stableHostID()
            let verifier = randomBase64URL(byteCount: 48)
            let state = randomBase64URL(byteCount: 32)
            let nonce = randomBase64URL(byteCount: 32)
            let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()
            let (newListener, redirectURI) = try await startLoopbackListener()
            listener = newListener

            var components = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
            var items = [
                URLQueryItem(name: "client_id", value: credentials?.clientID ?? "dynamic_agent_client"),
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "redirect_uri", value: redirectURI),
                URLQueryItem(name: "scope", value: "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"),
                URLQueryItem(name: "resource", value: resource),
                URLQueryItem(name: "state", value: state),
                URLQueryItem(name: "nonce", value: nonce),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "code_challenge", value: challenge)
            ]
            if credentials == nil {
                items.append(URLQueryItem(name: "agent_name_hint", value: "PostPilot"))
            } else if let idToken = credentials?.idToken, !idToken.isEmpty {
                items.append(URLQueryItem(name: "id_token_hint", value: idToken))
            }
            items.append(URLQueryItem(name: "ext_agent_host_id", value: hostID))
            components.queryItems = items
            guard let url = components.url else { throw ChatGPTError.invalidAuthorizationURL }

            let callback = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                callbackContinuation = continuation
                authRequest = ChatGPTAuthRequest(url: url)
            }
            authRequest = nil
            listener?.cancel()
            listener = nil
            guard let response = URLComponents(url: callback, resolvingAgainstBaseURL: false),
                  response.queryItems?.first(where: { $0.name == "state" })?.value == state else {
                throw ChatGPTError.stateMismatch
            }
            if let error = response.queryItems?.first(where: { $0.name == "error" })?.value {
                throw ChatGPTError.authorizationDenied(error)
            }
            guard let code = response.queryItems?.first(where: { $0.name == "code" })?.value,
                  let issuedClientID = response.queryItems?.first(where: { $0.name == "client_id" })?.value else {
                throw ChatGPTError.missingAuthorizationCode
            }
            if let oldID = credentials?.clientID, oldID != issuedClientID {
                throw ChatGPTError.clientMismatch
            }

            let tokenData = try await exchangeCode(code, clientID: issuedClientID, verifier: verifier, redirectURI: redirectURI)
            guard tokenData.scope?.split(separator: " ").contains("chatgpt.tokens.use.direct") == true,
                  let idToken = tokenData.idToken, let refreshToken = tokenData.refreshToken else {
                throw ChatGPTError.planPermissionMissing
            }
            let identity = try await validateIDToken(idToken, clientID: issuedClientID, nonce: nonce)
            let saved = ChatGPTCredentials(clientID: issuedClientID, accessToken: tokenData.accessToken,
                                           refreshToken: refreshToken, idToken: idToken,
                                           email: identity.email, subject: identity.subject,
                                           expiresAt: Date().addingTimeInterval(TimeInterval(tokenData.expiresIn)))
            try saveCredentials(saved)
            credentials = saved
            isConnected = true
            status = saved.email.isEmpty ? "Mit ChatGPT verbunden." : "Mit ChatGPT verbunden als \(saved.email)."
        } catch {
            authRequest = nil
            listener?.cancel()
            listener = nil
            status = error.localizedDescription
        }
    }

    func cancelSignIn() {
        authRequest = nil
        listener?.cancel()
        listener = nil
        callbackContinuation?.resume(throwing: ChatGPTError.cancelled)
        callbackContinuation = nil
    }

    func signOut() {
        listener?.cancel()
        listener = nil
        authRequest = nil
        callbackContinuation?.resume(throwing: ChatGPTError.cancelled)
        callbackContinuation = nil
        deleteCredentials()
        credentials = nil
        isConnected = false
        status = "Von ChatGPT abgemeldet."
    }

    func analyze(_ text: String) async -> (result: DocumentAIResult?, status: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, "Auf dem Dokument wurde kein Text erkannt. Die KI konnte es nicht prüfen.")
        }
        guard var current = credentials else {
            return (nil, "Bitte zuerst unter Einstellungen mit ChatGPT verbinden. Der Brieftext wurde nicht gesendet.")
        }
        do {
            if current.expiresAt < Date().addingTimeInterval(90) {
                current = try await refresh(current)
                try saveCredentials(current)
                credentials = current
            }
            let models = try await listModels(accessToken: current.accessToken)
            guard let model = models.first else { throw ChatGPTError.noModels }
            let prompt = """
            Prüfe den OCR-Text eines eingescannten deutschen Briefs als Ganzes. Bestimme die Dokumentart des tatsächlich vorliegenden Blatts, nicht die Art einer erwähnten Anlage. Unterscheide das Datum dieses Briefs von zitierten oder erwähnten Daten. Ein Brief, der nur eine Anlage zu einer Stellungnahme übersendet, ist Begleitschreiben und keine Stellungnahme. Nenne ein Blatt nur Stellungnahme, wenn es selbst eine eigene inhaltliche Äußerung enthält. Bei Unsicherheit nenne es Gerichtsschreiben. Übernimm ein Aktenzeichen nur, wenn es im Text steht; korrigiere OCR-Verwechslungen vorsichtig. Verwende category genau Gericht, Versicherung, Vertrag, Behörde, Gesundheit oder Sonstiges. Erfinde keine Angaben.

            Antworte ausschließlich mit einem JSON-Objekt mit genau diesen Schlüsseln: {"category":"...","documentType":"...","letterDateISO":"YYYY-MM-DD oder leer","caseNumber":"... oder leer","confidence":0,"reason":"..."}

            OCR-Text:
            \(String(text.prefix(16000)))
            """
            let answer = try await requestResponse(prompt, model: model, accessToken: current.accessToken)
            guard let data = answer.data(using: .utf8),
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let category = object["category"] as? String,
                  let documentType = object["documentType"] as? String,
                  let date = object["letterDateISO"] as? String,
                  let caseNumber = object["caseNumber"] as? String,
                  let confidence = object["confidence"] as? Int,
                  let reason = object["reason"] as? String else { throw ChatGPTError.invalidModelResponse }
            return (DocumentAIResult(category: category, documentType: documentType, letterDateISO: date,
                                     caseNumber: caseNumber, confidence: confidence, reason: reason), "")
        } catch {
            return (nil, "Die ChatGPT-Prüfung ist fehlgeschlagen: \(error.localizedDescription)")
        }
    }

    private func startLoopbackListener() async throws -> (NWListener, String) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(NWListener, String), Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue else {
                        listener.stateUpdateHandler = nil
                        continuation.resume(throwing: ChatGPTError.listenerUnavailable)
                        return
                    }
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: (listener, "http://127.0.0.1:\(port)/auth/callback"))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let service = self else { connection.cancel(); return }
                connection.start(queue: service.queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, error in
                    guard let data, let request = String(data: data, encoding: .utf8),
                          let firstLine = request.components(separatedBy: "\r\n").first,
                          let target = firstLine.split(separator: " ").dropFirst().first,
                          let port = listener.port?.rawValue,
                          let callback = URL(string: "http://127.0.0.1:\(port)\(target)") else {
                        connection.cancel()
                        Task { @MainActor in service.resolveCallback(.failure(error ?? ChatGPTError.missingAuthorizationCode)) }
                        return
                    }
                    let body = "PostPilot hat die ChatGPT-Anmeldung erhalten. Du kannst dieses Fenster schließen."
                    let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    Task { @MainActor in
                        service.resolveCallback(.success(callback))
                    }
                }
            }
            listener.start(queue: queue)
        }
    }

    private func resolveCallback(_ result: Result<URL, Error>) {
        guard let continuation = callbackContinuation else { return }
        callbackContinuation = nil
        continuation.resume(with: result)
    }

    private func exchangeCode(_ code: String, clientID: String, verifier: String, redirectURI: String) async throws -> TokenResponse {
        let fields = ["grant_type": "authorization_code", "client_id": clientID, "code": code,
                      "code_verifier": verifier, "redirect_uri": redirectURI, "resource": resource]
        let data = try await postForm("https://auth.openai.com/api/accounts/oauth/token", fields: fields)
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private func refresh(_ old: ChatGPTCredentials) async throws -> ChatGPTCredentials {
        let fields = ["grant_type": "refresh_token", "client_id": old.clientID,
                      "refresh_token": old.refreshToken, "resource": resource]
        let data = try await postForm("https://auth.openai.com/api/accounts/oauth/token", fields: fields)
        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        if let scope = token.scope, !scope.split(separator: " ").contains("chatgpt.tokens.use.direct") {
            throw ChatGPTError.planPermissionMissing
        }
        return ChatGPTCredentials(clientID: old.clientID, accessToken: token.accessToken,
                                  refreshToken: token.refreshToken ?? old.refreshToken, idToken: token.idToken ?? old.idToken,
                                  email: old.email, subject: old.subject,
                                  expiresAt: Date().addingTimeInterval(TimeInterval(token.expiresIn)))
    }

    private func validateIDToken(_ token: String, clientID: String, nonce: String) async throws -> (subject: String, email: String) {
        let parts = token.split(separator: ".")
        guard parts.count == 3, let headerData = Data(base64URL: String(parts[0])),
              let claimsData = Data(base64URL: String(parts[1])), let signature = Data(base64URL: String(parts[2])),
              let header = try JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              header["alg"] as? String == "RS256", let keyID = header["kid"] as? String,
              let claims = try JSONSerialization.jsonObject(with: claimsData) as? [String: Any],
              claims["iss"] as? String == "https://auth.openai.com",
              ((claims["aud"] as? String == clientID) || ((claims["aud"] as? [String])?.contains(clientID) == true)),
              claims["nonce"] as? String == nonce,
              let expiry = claims["exp"] as? TimeInterval, expiry > Date().timeIntervalSince1970,
              let subject = claims["sub"] as? String else { throw ChatGPTError.invalidIdentityToken }
        let (jwksData, _) = try await URLSession.shared.data(from: URL(string: "https://auth.openai.com/.well-known/jwks.json")!)
        guard let jwks = try JSONSerialization.jsonObject(with: jwksData) as? [String: Any],
              let keys = jwks["keys"] as? [[String: Any]],
              let key = keys.first(where: { $0["kid"] as? String == keyID }),
              let modulus = key["n"] as? String, let exponent = key["e"] as? String else {
            throw ChatGPTError.identityKeyUnavailable
        }
        let publicKeyData = Self.rsaPublicKeyDER(modulus: Data(base64URL: modulus)!, exponent: Data(base64URL: exponent)!)
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                        kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
                                        kSecAttrKeySizeInBits as String: (Data(base64URL: modulus)!.count * 8)]
        var keyError: Unmanaged<CFError>?
        guard let publicKey = SecKeyCreateWithData(publicKeyData as CFData, attributes as CFDictionary, &keyError) else {
            throw ChatGPTError.identityKeyUnavailable
        }
        let signedBytes = Data("\(parts[0]).\(parts[1])".utf8)
        var verifyError: Unmanaged<CFError>?
        guard SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    signedBytes as CFData, signature as CFData, &verifyError) else {
            throw ChatGPTError.invalidIdentityToken
        }
        return (subject, claims["email"] as? String ?? "")
    }

    private static func rsaPublicKeyDER(modulus: Data, exponent: Data) -> Data {
        func integer(_ value: Data) -> Data {
            var bytes = [UInt8](value)
            while bytes.count > 1 && bytes.first == 0 { bytes.removeFirst() }
            if let first = bytes.first, first & 0x80 != 0 { bytes.insert(0, at: 0) }
            return der(tag: 0x02, body: Data(bytes))
        }
        return der(tag: 0x30, body: integer(modulus) + integer(exponent))
    }

    private static func der(tag: UInt8, body: Data) -> Data {
        var result = Data([tag])
        if body.count < 128 { result.append(UInt8(body.count)) }
        else {
            var length = body.count
            var bytes: [UInt8] = []
            while length > 0 { bytes.insert(UInt8(length & 0xff), at: 0); length >>= 8 }
            result.append(0x80 | UInt8(bytes.count)); result.append(contentsOf: bytes)
        }
        result.append(body)
        return result
    }

    private func listModels(accessToken: String) async throws -> [String] {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        try checkHTTP(response, data: data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = object["models"] as? [[String: Any]] else { throw ChatGPTError.noModels }
        return models.filter { $0["visibility"] as? String == "list" }.compactMap { $0["slug"] as? String }
    }

    private func requestResponse(_ prompt: String, model: String, accessToken: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "input": prompt, "store": false, "stream": true])
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ChatGPTError.inferenceFailed("Die ChatGPT-Anfrage wurde abgelehnt.")
        }
        var output = ""
        var completed = false
        for try await line in bytes.lines where line.hasPrefix("data: ") {
            let json = String(line.dropFirst(6))
            guard let data = json.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            if type == "response.output_text.delta", let delta = event["delta"] as? String { output += delta }
            if type == "response.failed" || type == "response.incomplete" || type == "error" {
                throw ChatGPTError.inferenceFailed("Die ChatGPT-Prüfung wurde nicht fertiggestellt.")
            }
            if type == "response.completed" { completed = true }
        }
        guard completed else { throw ChatGPTError.inferenceFailed("Die ChatGPT-Antwort wurde unterbrochen.") }
        return output
    }

    private func postForm(_ url: String, fields: [String: String]) async throws -> Data {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = components.percentEncodedQuery?.data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        try checkHTTP(response, data: data)
        return data
    }

    private func checkHTTP(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { ($0["error_description"] as? String) ?? (($0["error"] as? [String: Any])?["message"] as? String) }
            throw ChatGPTError.server(message ?? "Bitte ChatGPT-Anmeldung und Nutzungsfreigabe prüfen.")
        }
    }

    private func stableHostID() -> String {
        let defaultsKey = "postpilot.chatgpt.host-id"
        if let existing = UserDefaults.standard.string(forKey: defaultsKey) { return existing }
        let value = "urn:uuid:\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(value, forKey: defaultsKey)
        return value
    }

    private func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncodedString()
    }

    private func loadCredentials() -> ChatGPTCredentials? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: keychainService,
                                    kSecAttrAccount as String: keychainAccount,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return try? JSONDecoder().decode(ChatGPTCredentials.self, from: data)
    }

    private func saveCredentials(_ value: ChatGPTCredentials) throws {
        let data = try JSONEncoder().encode(value)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: keychainService,
                                    kSecAttrAccount as String: keychainAccount]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let result = SecItemAdd(item as CFDictionary, nil)
        guard result == errSecSuccess else { throw ChatGPTError.keychain(Int(result)) }
    }

    private func deleteCredentials() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: keychainService,
                       kSecAttrAccount as String: keychainAccount] as CFDictionary)
    }
}

private struct TokenResponse: Decodable {
    let accessToken: String
    let refreshToken: String?
    let idToken: String?
    let expiresIn: Int
    let scope: String?
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token", idToken = "id_token"
        case expiresIn = "expires_in", scope
    }
}

private enum ChatGPTError: LocalizedError {
    case invalidAuthorizationURL, listenerUnavailable, stateMismatch, authorizationDenied(String)
    case missingAuthorizationCode, clientMismatch, planPermissionMissing, invalidIdentityToken
    case identityKeyUnavailable, noModels, invalidModelResponse, cancelled, keychain(Int), server(String), inferenceFailed(String)
    var errorDescription: String? {
        switch self {
        case .invalidAuthorizationURL: "ChatGPT-Anmeldung konnte nicht vorbereitet werden."
        case .listenerUnavailable: "Die sichere Anmeldung konnte nicht gestartet werden."
        case .stateMismatch: "Die Anmeldung wurde aus Sicherheitsgründen abgebrochen."
        case .authorizationDenied: "Die ChatGPT-Freigabe wurde abgebrochen oder abgelehnt."
        case .missingAuthorizationCode: "ChatGPT hat keinen Anmeldecode zurückgegeben."
        case .clientMismatch: "Die ChatGPT-Anmeldung gehört zu einer anderen App-Verbindung."
        case .planPermissionMissing: "Die Freigabe zur Nutzung deines ChatGPT-Abos wurde nicht erteilt."
        case .invalidIdentityToken: "Die ChatGPT-Anmeldung konnte nicht sicher bestätigt werden."
        case .identityKeyUnavailable: "Der OpenAI-Anmeldeschlüssel konnte nicht geprüft werden."
        case .noModels: "Für dieses ChatGPT-Konto wurde kein verfügbares KI-Modell gefunden."
        case .invalidModelResponse: "Die KI-Antwort konnte nicht gelesen werden."
        case .cancelled: "Anmeldung abgebrochen."
        case .keychain(let code): "Die ChatGPT-Anmeldung konnte nicht sicher gespeichert werden (\(code))."
        case .server(let message), .inferenceFailed(let message): message
        }
    }
}

private extension Data {
    init?(base64URL value: String) {
        var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
    func base64URLEncodedString() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private struct ChatGPTSignInSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

extension ChatGPTService {
    @ViewBuilder func signInSheet(for request: ChatGPTAuthRequest) -> some View {
        ChatGPTSignInSheet(url: request.url)
            .ignoresSafeArea()
    }
}
