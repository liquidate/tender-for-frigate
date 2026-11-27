import Foundation
import Security

/// A client certificate (a .p12 file) for a server behind a proxy that asks for one (mutual TLS,
/// such as Cloudflare's mTLS or nginx with `ssl_verify_client`). One per server, in the Keychain
/// next to the password. It is offered to the hosts of that server (its address and its remote
/// address) only when they ask for a certificate; other servers never see it.
enum ClientCertificate {
    enum ImportError: LocalizedError {
        case wrongPassword, invalid

        var errorDescription: String? {
            switch self {
            case .wrongPassword: return L("Wrong password for this certificate.")
            case .invalid: return L("This file does not hold a certificate with its private key.")
            }
        }
    }

    /// The identity in a .p12 file.
    static func identity(p12: Data, password: String) throws -> SecIdentity {
        var items: CFArray?
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        // On the Mac an import also adds the certificate to the login keychain (and fails as a
        // duplicate when it is there already); the app keeps its own copy, so memory only.
        if #available(iOS 18.0, macCatalyst 18.0, *) { options[kSecImportToMemoryOnly as String] = true }
        let status = SecPKCS12Import(p12 as CFData, options as CFDictionary, &items)
        if status == errSecAuthFailed { throw ImportError.wrongPassword }
        guard status == errSecSuccess,
              let first = (items as? [[String: Any]])?.first,
              let ref = first[kSecImportItemIdentity as String] else { throw ImportError.invalid }
        return ref as! SecIdentity
    }

    /// The certificate's name (its common name), for the settings row.
    static func name(of identity: SecIdentity) -> String {
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        return cert.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? L("Client certificate")
    }

    // MARK: Stored per server

    private static func fileAccount(_ id: UUID) -> String { id.uuidString + ".p12" }
    private static func passwordAccount(_ id: UUID) -> String { id.uuidString + ".p12-password" }

    static func save(p12: Data, password: String, for id: UUID) {
        Keychain.write(p12.base64EncodedString(), account: fileAccount(id))
        Keychain.write(password, account: passwordAccount(id))
        cache.withLock { $0[id] = nil }
    }

    static func remove(for id: UUID) {
        Keychain.delete(account: fileAccount(id))
        Keychain.delete(account: passwordAccount(id))
        cache.withLock { $0[id] = nil }
    }

    /// The server's certificate, if it has one.
    static func stored(for id: UUID) -> SecIdentity? {
        if let hit = cache.withLock({ $0[id] }) { return hit }
        guard let text = Keychain.read(account: fileAccount(id)), let data = Data(base64Encoded: text),
              let identity = try? identity(p12: data, password: Keychain.read(account: passwordAccount(id)) ?? "") else { return nil }
        cache.withLock { $0[id] = identity }
        return identity
    }

    private static let cache = Locked<[UUID: SecIdentity]>([:])

    // MARK: Which host gets which certificate

    /// Host (lowercased) → identity, for the saved servers.
    private static let byHost = Locked<[String: SecIdentity]>([:])
    /// The connect screen's certificate while it tests addresses, before anything is saved.
    private static let draft = Locked<(identity: SecIdentity, hosts: Set<String>)?>(nil)

    /// Call when the servers change.
    static func update(servers: [ServerConfig]) {
        var map: [String: SecIdentity] = [:]
        for server in servers {
            guard let identity = stored(for: server.id) else { continue }
            for host in hosts(of: server.url, server.remoteURL) { map[host] = identity }
        }
        byHost.withLock { $0 = map }
    }

    /// The connect screen: use `identity` for these addresses until `nil` is set.
    static func setDraft(_ identity: SecIdentity?, for urls: [URL]) {
        draft.withLock { $0 = identity.map { ($0, Set(urls.compactMap { $0.host?.lowercased() })) } }
    }

    private static func hosts(of raws: String?...) -> [String] {
        raws.compactMap { $0.flatMap(ServerConfig.normalizedURL)?.host?.lowercased() }
    }

    static func identity(forHost host: String) -> SecIdentity? {
        let host = host.lowercased()
        if let d = draft.withLock({ $0 }), d.hosts.contains(host) { return d.identity }
        return byHost.withLock { $0[host] }
    }

    /// True when requests to `url` carry a certificate.
    static func applies(to url: URL) -> Bool {
        url.host.map { identity(forHost: $0) != nil } ?? false
    }

    /// The address to give AVFoundation, which cannot present a certificate itself: through
    /// `HLSProxy` when the server wants one, else `url` as it is.
    static func playable(_ url: URL) -> URL {
        applies(to: url) ? HLSProxy.shared.url(for: url) : url
    }

    /// A proxy turned the request away before it reached Frigate: Cloudflare's block page (403
    /// from its servers), or nginx's "No required SSL certificate was sent" (400).
    static func isRefusal(_ http: HTTPURLResponse, body: Data) -> Bool {
        let server = (http.value(forHTTPHeaderField: "Server") ?? "").lowercased()
        if http.statusCode == 403 && server.contains("cloudflare") { return true }
        return http.statusCode == 400 && String(decoding: body.prefix(2048), as: UTF8.self).contains("SSL certificate")
    }

    /// The answer to an authentication challenge: the certificate when the host asks for one
    /// that we have, the system's handling for everything else.
    static func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate,
              let identity = identity(forHost: challenge.protectionSpace.host) else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
    }
}

/// Session delegate that presents the client certificate. Shared by the app's URL sessions.
final class ClientCertificateDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    static let shared = ClientCertificateDelegate()

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disposition, credential) = ClientCertificate.answer(challenge)
        completionHandler(disposition, credential)
    }
}

/// A value behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}
