import Foundation
import Network

nonisolated struct LastFMProxyError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

nonisolated struct LastFMProxySettings: Equatable {
    enum Mode: String, CaseIterable, Codable {
        case system, socks5, httpCONNECT

        var title: String {
            switch self {
            case .system: return "System settings"
            case .socks5: return "SOCKS5"
            case .httpCONNECT: return "HTTP CONNECT"
            }
        }
    }

    var mode: Mode = .system
    var host = ""
    var port = ""
    var username = ""
    var password = ""

    func validated() throws -> Self {
        guard mode != .system else { return Self() }
        var value = self
        value.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.host.hasPrefix("["), value.host.hasSuffix("]"),
           IPv6Address(String(value.host.dropFirst().dropLast())) != nil {
            value.host = String(value.host.dropFirst().dropLast())
        }
        guard Self.validHost(value.host) else {
            throw LastFMProxyError("Enter a hostname or IP address.")
        }
        let digits = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(digits), number > 0 else {
            throw LastFMProxyError("Enter a port from 1 to 65535.")
        }
        value.port = String(number)
        if username.isEmpty && !password.isEmpty {
            throw LastFMProxyError("Enter a username for the proxy password.")
        }
        if mode == .socks5, !username.isEmpty,
           password.isEmpty || username.utf8.count > 255 || password.utf8.count > 255 {
            throw LastFMProxyError("SOCKS5 requires a username and password of 1–255 bytes each.")
        }
        if mode == .httpCONNECT,
           username.contains(":") || (username + password).rangeOfCharacter(from: .controlCharacters) != nil {
            throw LastFMProxyError("HTTP proxy credentials contain an unsupported character.")
        }
        return value
    }

    private static func validHost(_ host: String) -> Bool {
        if IPv6Address(host) != nil || IPv4Address(host) != nil { return true }
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard !name.isEmpty, name.utf8.count <= 253,
              !name.allSatisfy({ $0.isNumber || $0 == "." }) else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    func configuration() throws -> URLSessionConfiguration {
        let settings = try validated()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 20
        guard settings.mode != .system else { return configuration }

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(settings.host), port: NWEndpoint.Port(settings.port)!)
        var proxy = settings.mode == .socks5
            ? ProxyConfiguration(socksv5Proxy: endpoint)
            : ProxyConfiguration(httpCONNECTProxy: endpoint)
        proxy.allowFailover = false
        if !settings.username.isEmpty {
            proxy.applyCredential(username: settings.username, password: settings.password)
        }
        configuration.proxyConfigurations = [proxy]
        return configuration
    }
}

/// Only the endpoint and the presence of credentials belong in preferences. Binding the
/// Keychain item to that endpoint also makes an interrupted change fail closed on launch.
nonisolated struct LastFMProxyStore {
    private struct Endpoint: Codable, Equatable {
        var mode: LastFMProxySettings.Mode
        var host: String
        var port: String
        var authenticated: Bool
    }

    private struct Credentials: Codable {
        var endpoint: Endpoint
        var username: String
        var password: String
    }

    let defaults: UserDefaults
    let keychainService: String
    var writeCredential: @Sendable (String, String, String) -> Bool = { value, service, account in
        KeychainStore.set(value, service: service, account: account)
    }
    static let standard = Self(defaults: .standard, keychainService: "com.bolar.playstatus.lastfm.proxy")
    static let preference = "lastFMProxy.v1"
    private let account = "credentials"

    func load() throws -> LastFMProxySettings {
        guard let stored = defaults.object(forKey: Self.preference) else { return LastFMProxySettings() }
        guard let data = stored as? Data, let endpoint = try? JSONDecoder().decode(Endpoint.self, from: data) else {
            throw LastFMProxyError("Could not read the saved Last.fm proxy settings.")
        }
        var settings = LastFMProxySettings(mode: endpoint.mode, host: endpoint.host, port: endpoint.port)
        if endpoint.authenticated {
            guard endpoint.mode != .system,
                  let stored = KeychainStore.get(service: keychainService, account: account),
                  let credentials = try? JSONDecoder().decode(Credentials.self, from: Data(stored.utf8)),
                  credentials.endpoint == endpoint, !credentials.username.isEmpty else {
                throw LastFMProxyError("Could not read the saved proxy credentials from Keychain.")
            }
            settings.username = credentials.username
            settings.password = credentials.password
        }
        return try settings.validated()
    }

    func save(_ draft: LastFMProxySettings) throws {
        let settings = try draft.validated()
        let endpoint = Endpoint(mode: settings.mode, host: settings.host, port: settings.port,
                                authenticated: !settings.username.isEmpty)
        let data = try JSONEncoder().encode(endpoint)
        if endpoint.authenticated {
            let credentials = Credentials(endpoint: endpoint, username: settings.username, password: settings.password)
            let value = String(decoding: try JSONEncoder().encode(credentials), as: UTF8.self)
            guard writeCredential(value, keychainService, account) else {
                throw LastFMProxyError("Could not save the proxy credentials in Keychain.")
            }
        } else if let previous = defaults.object(forKey: Self.preference) {
            // Unauthenticated routes never need to touch Keychain unless replacing credentials.
            let oldEndpoint = (previous as? Data).flatMap { try? JSONDecoder().decode(Endpoint.self, from: $0) }
            if oldEndpoint?.authenticated != false && !KeychainStore.delete(service: keychainService, account: account) {
                throw LastFMProxyError("Could not remove the previous proxy credentials from Keychain.")
            }
        }
        defaults.set(data, forKey: Self.preference)
    }
}
