import Foundation
import VoicePanelCore

/// Only the explicitly enabled loopback provider receives the final text.
/// Never follow redirects, use stored credentials, or retry on a failure.
enum LocalTextNaturalizer {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    static func run(
        original: String, configuration: TextNaturalization.Configuration
    ) async -> TextNaturalization.Result {
        func fallback(_ outcome: TextNaturalization.Outcome) -> TextNaturalization.Result {
            TextNaturalization.Result(text: original, outcome: outcome)
        }
        guard !Task.isCancelled else { return fallback(.cancelled) }
        guard let body = TextNaturalization.requestBody(original: original, configuration: configuration),
            let url = URL(string: "http://127.0.0.1:11434/api/chat")
        else { return fallback(.skipped) }

        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = TextNaturalization.timeout
        sessionConfiguration.timeoutIntervalForResource = TextNaturalization.timeout
        sessionConfiguration.httpShouldSetCookies = false
        sessionConfiguration.urlCredentialStorage = nil
        sessionConfiguration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        let session = URLSession(configuration: sessionConfiguration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                http.url == url,
                http.expectedContentLength <= Int64(TextNaturalization.maximumResponseBytes)
            else { return fallback(.unavailable) }
            var data = Data()
            for try await byte in bytes {
                guard !Task.isCancelled else { return fallback(.cancelled) }
                guard data.count < TextNaturalization.maximumResponseBytes else { return fallback(.rejected) }
                data.append(byte)
            }
            guard !Task.isCancelled else { return fallback(.cancelled) }
            return TextNaturalization.evaluate(original: original, configuration: configuration, response: data)
        } catch {
            return fallback(Task.isCancelled ? .cancelled : .unavailable)
        }
    }
}
