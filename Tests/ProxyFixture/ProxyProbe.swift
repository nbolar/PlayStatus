import Foundation
import CFNetwork
import Security

// The fixture trusts its temporary certificate only, with normal hostname checks.
final class FixtureTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let anchor: SecCertificate

    init(der: URL) throws {
        let data = try Data(contentsOf: der)
        anchor = SecCertificateCreateWithData(nil, data as CFData)!
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        LastFMRedirectPolicy().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                          newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

@main
struct ProxyProbe {
    static func main() async throws {
        let args = CommandLine.arguments
        if ["seed", "restore", "cleanup"].contains(args[1]) {
            try await relaunch(args)
            return
        }
        let mode = LastFMProxySettings.Mode(rawValue: args[1])!
        let env = ProcessInfo.processInfo.environment
        let settings = LastFMProxySettings(mode: mode, host: "127.0.0.1", port: args[2],
                                          username: env["FIXTURE_USER"] ?? "", password: env["FIXTURE_PASSWORD"] ?? "")
        let configuration = try settings.configuration()
        if let fallback = env["FIXTURE_SYSTEM_PROXY"], let port = Int(fallback) {
            configuration.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPSEnable: true, kCFNetworkProxiesHTTPSProxy: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort: port
            ]
        }
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        let trust = try FixtureTrust(der: URL(fileURLWithPath: args[4]))
        let session = URLSession(configuration: configuration,
                                 delegate: env["FIXTURE_DEFAULT_TRUST"] == "1" ? nil : trust, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            var request = URLRequest(url: URL(string: args[3])!)
            if request.url?.path == "/redirect" {
                request.httpMethod = "POST"
                request.httpBody = Data("fixture".utf8)
            }
            let (data, response) = try await session.data(for: request)
            if request.httpMethod == "POST" {
                exit((response as? HTTPURLResponse)?.statusCode == 307 ? 0 : 1)
            }
            guard (response as? HTTPURLResponse)?.statusCode == 200, data == Data("fixture".utf8) else {
                exit(1)
            }
        } catch {
            print("URLSession error \((error as NSError).code)")
            exit(1)
        }
    }
    // Two distinct processes share only the test suite, its Keychain item and pending.json.
    private static func relaunch(_ args: [String]) async throws {
        let suite = args[2]
        let defaults = UserDefaults(suiteName: suite)!
        let store = LastFMProxyStore(defaults: defaults, keychainService: suite)
        if args[1] == "cleanup" {
            defaults.removePersistentDomain(forName: suite)
            guard KeychainStore.delete(service: suite, account: "credentials") else { exit(1) }
            return
        }
        let directory = URL(fileURLWithPath: args[3], isDirectory: true)
        let queue = ScrobbleQueue(rootURL: directory)
        let play = try JSONDecoder().decode(ScrobbleSubmission.self, from: Data(contentsOf: directory.appendingPathComponent("play.json")))
        let trust = try FixtureTrust(der: directory.appendingPathComponent("cert.der"))
        let client = LastFMClient(proxyStore: store, endpoint: URL(string: args[4])!,
                                  apiKey: UUID().uuidString, sharedSecret: UUID().uuidString) {
            URLSession(configuration: $0, delegate: trust, delegateQueue: nil)
        }
        if args[1] == "seed" {
            let env = ProcessInfo.processInfo.environment
            _ = try await client.applyProxy(LastFMProxySettings(mode: .socks5, host: "127.0.0.1", port: args[5],
                                                               username: env["FIXTURE_USER"]!, password: env["FIXTURE_PASSWORD"]!))
            await queue.enqueue(play)
            guard defaults.synchronize() else { exit(1) }
        } else {
            guard await queue.pendingCount() == 1 else { exit(1) }
            let file = directory.appendingPathComponent("pending.json")
            let restored = try JSONDecoder().decode([ScrobbleSubmission].self, from: Data(contentsOf: file))
            guard restored == [play] else { exit(1) }
            let outcome = await queue.flush(sessionKey: UUID().uuidString, client: client)
            guard outcome == .sent(1), await queue.pendingCount() == 0 else { exit(1) }
        }
    }
}
