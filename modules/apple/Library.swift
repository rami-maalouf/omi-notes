#if os(iOS)
import CryptoKit
import Foundation
import Security

struct OmiError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct SavedNote: Codable {
    enum Delivery: String, Codable {
        case local, queued, sent
        var label: String {
            switch self {
            case .local: return "On This iPhone"
            case .queued: return "Queued for Mac"
            case .sent: return "Delivered to Mac"
            }
        }
    }

    let id: UUID
    let createdAt: Date
    let text: String
    var delivery: Delivery = .local
    var destination: String?

    var snapshot: [String: Any] {
        let preview = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return [
            "id": id.uuidString.lowercased(),
            "date": createdAt.formatted(date: .abbreviated, time: .shortened),
            "text": text,
            "title": preview.count > 64 ? String(preview.prefix(64)) + "…" : preview,
            "delivery": delivery.label
        ]
    }

    var payload: [String: String] {
        ["id": id.uuidString.lowercased(), "createdAt": ISO8601DateFormatter().string(from: createdAt), "text": text]
    }
}

struct DraftNote: Codable {
    let id: UUID
    let createdAt: Date
    let text: String
}

struct Library: Codable {
    var notes = [SavedNote]()
    var draft: DraftNote?
    var pendant: UUID?
    var armed = false
}

final class LibraryFile {
    private let path: URL
    private var folder: URL

    init(in data: URL) {
        folder = data.appendingPathComponent("omi-notes", isDirectory: true)
        path = folder.appendingPathComponent("library.json")
    }

    func read() throws -> Library {
        do {
            return try JSONDecoder().decode(Library.self, from: Data(contentsOf: path))
        } catch CocoaError.fileReadNoSuchFile {
            return Library()
        }
    }

    func write(_ library: Library) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try JSONEncoder().encode(library).write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

struct Receiver: Codable {
    let url: URL
    let fingerprint: String
    let token: String

    init(address: String, fingerprint: String, token: String) throws {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", let host = parts.host?.lowercased(), Self.local(host),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path == "" || parts.path == "/", let url = parts.url else {
            throw OmiError("Enter the HTTPS address of the Mac on your home network.")
        }
        let pin = fingerprint.lowercased().filter { !$0.isWhitespace && $0 != ":" }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        guard pin.count == 64, pin.unicodeScalars.allSatisfy(hex.contains) else {
            throw OmiError("Enter the 64-character certificate fingerprint printed by the receiver.")
        }
        guard token.count == 64, token.unicodeScalars.allSatisfy(hex.contains) else {
            throw OmiError("Enter the 64-character pairing key printed by the receiver.")
        }
        self.url = url
        self.fingerprint = pin
        self.token = token
    }

    private static func local(_ host: String) -> Bool {
        if host.hasSuffix(".local"), host.count > 6 { return true }
        let fields = host.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4 else { return false }
        let octets = fields.compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        return octets[0] == 10 ||
            (octets[0] == 172 && (16...31).contains(octets[1])) ||
            (octets[0] == 192 && octets[1] == 168)
    }

    func request(_ path: String, note: SavedNote? = nil) -> URLRequest {
        var request = URLRequest(url: url.appendingPathComponent(path), timeoutInterval: 8)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let note {
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: note.payload)
        }
        return request
    }

    static func load() throws -> Receiver? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else {
            throw OmiError("Couldn’t read the receiver pairing from the Keychain.")
        }
        return try JSONDecoder().decode(Receiver.self, from: data)
    }

    static func store(_ receiver: Receiver?) throws {
        let query = keychainQuery
        guard let receiver else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw OmiError("Couldn’t remove the receiver pairing.")
            }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(receiver),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw OmiError("Couldn’t save the receiver pairing to the Keychain.") }
    }

    private static var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.rami.ominotes.receiver",
         kSecAttrAccount as String: "home", kSecAttrSynchronizable as String: false]
    }
}

final class PinnedSession: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let fingerprint: String
    init(_ fingerprint: String) { self.fingerprint = fingerprint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let certificate = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let digest = SHA256.hash(data: SecCertificateCopyData(certificate) as Data)
            .map { String(format: "%02x", $0) }.joined()
        guard digest == fingerprint else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func send(_ request: URLRequest, receiver: Receiver, completion: @escaping (Int?) -> Void) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 10
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: PinnedSession(receiver.fingerprint), delegateQueue: nil)
        session.dataTask(with: request) { _, response, error in
            session.finishTasksAndInvalidate()
            let status = error == nil ? (response as? HTTPURLResponse)?.statusCode : nil
            DispatchQueue.main.async { completion(status) }
        }.resume()
    }
}
#endif
