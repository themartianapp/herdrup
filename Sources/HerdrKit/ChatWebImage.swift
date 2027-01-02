import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A picture from the web named in an assistant reply (`![alt](https://…)` or
/// `<img src="https://…">`): which addresses are accepted, and how one is fetched.
///
/// The chat fetches it without asking (the owner's decision), which shows the reader's IP address
/// to the site, and an address written by a manipulated agent can carry data out. So a fetch
/// sends nothing but the address, and never goes to this device or a local network.
public enum ChatWebImage {
    public static let maxBytes = 10 * 1024 * 1024
    static let timeout: TimeInterval = 15
    static let maxRedirects = 5
    private static let maxAddressBytes = 4096
    private static let maxHostBytes = 253
    private static let mimes = ["image/png", "image/jpeg", "image/gif", "image/webp"]

    /// An accepted `https` address.
    public struct Address: Hashable, Sendable {
        public let url: URL
        /// The host the request goes to, lowercased ASCII (punycode for international names).
        public let host: String

        public init?(_ raw: String) {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...maxAddressBytes).contains(text.utf8.count),
                  !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
                  let url = URL(string: text),
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
                  parts.scheme?.lowercased() == "https",
                  parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil,
                  let host = parts.encodedHost?.lowercased(), ChatWebImage.isPlainHost(host)
            else { return nil }
            self.url = url
            self.host = host
        }

        /// Whether the host is this device, or one only a local network answers for.
        var isPrivate: Bool { ChatWebImage.isPrivateHost(host) }
    }

    public struct Picture: Equatable, Sendable {
        public let data: Data
        /// By the file's own first bytes, never the site's word.
        public let mime: String
    }

    public enum Failure: Error, Equatable, Sendable {
        case refused, tooLarge, notPicture, timedOut, unavailable

        public var message: String {
            switch self {
            case .refused: return "HerdrUp does not load pictures from this address."
            case .tooLarge: return "This picture is too large to show."
            case .notPicture: return "This file is not a picture that can be shown here."
            case .timedOut: return "The site took too long to answer."
            case .unavailable: return "The picture could not be loaded."
            }
        }
    }

    // MARK: - Hosts

    /// An ASCII name without empty labels, or a bracketed IPv6 address without a zone.
    private static func isPlainHost(_ host: String) -> Bool {
        guard (1...maxHostBytes).contains(host.utf8.count) else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") {
            return host.utf8.dropFirst().dropLast().allSatisfy {
                isDigit($0) || (0x61...0x66).contains($0) || $0 == 0x3A || $0 == 0x2E // a-f ':' '.'
            }
        }
        let name = withoutRootDot(host)
        return name.utf8.allSatisfy {
            isDigit($0) || (0x61...0x7A).contains($0) || $0 == 0x2D || $0 == 0x2E || $0 == 0x5F // a-z '-' '.' '_'
        } && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty }
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }

    private static func withoutRootDot(_ host: String) -> Substring {
        host.hasSuffix(".") ? host.dropLast() : host[...]
    }

    private static func isPrivateHost(_ host: String) -> Bool {
        if host.hasPrefix("[") { return isPrivateIPv6(String(host.dropFirst().dropLast())) }
        let name = withoutRootDot(host)
        // inet_aton reads every spelling the system's resolver does: 127.1, 0x7f.1, 2130706433.
        var v4 = in_addr()
        if inet_aton(String(name), &v4) != 0 {
            return withUnsafeBytes(of: v4) { isPrivateIPv4($0[...]) }
        }
        // A name without a dot is found only through the network's own search domains.
        return !name.contains(".")
            || [".localhost", ".local", ".internal", ".lan", ".home.arpa"].contains(where: name.hasSuffix)
            || name == "home.arpa"
    }

    private static func isPrivateIPv4(_ bytes: Slice<UnsafeRawBufferPointer>) -> Bool {
        let first = bytes[bytes.startIndex], second = bytes[bytes.startIndex + 1]
        switch first {
        case 0, 10, 127, 224...255: return true
        case 100: return (64...127).contains(second)
        case 169: return second == 254
        case 172: return (16...31).contains(second)
        case 192: return second == 168
        default: return false
        }
    }

    private static func isPrivateIPv6(_ text: String) -> Bool {
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { return true }
        return withUnsafeBytes(of: v6) { bytes in
            if bytes[0] & 0xFE == 0xFC || bytes[0] == 0xFF { return true } // unique local, multicast
            if bytes[0] == 0xFE, bytes[1] & 0x80 != 0 { return true } // link-local, site-local
            if bytes[0] == 0x20, bytes[1] == 0x02 { return isPrivateIPv4(bytes[2..<6]) } // 6to4
            // ::, ::1 and the IPv4-compatible, IPv4-mapped and NAT64 forms end in an IPv4 address.
            let mapped = bytes[10] == 0xFF && bytes[11] == 0xFF
            if bytes[..<10].allSatisfy({ $0 == 0 }), mapped || (bytes[10] == 0 && bytes[11] == 0) {
                return isPrivateIPv4(bytes[12..<16])
            }
            if bytes[..<4].elementsEqual([0x00, 0x64, 0xFF, 0x9B]) { return isPrivateIPv4(bytes[12..<16]) }
            return false
        }
    }

    // MARK: - Fetching

    /// The address to follow for redirect number `hop` (from 1).
    static func redirect(to url: URL?, hop: Int) throws -> Address {
        guard hop <= maxRedirects else { throw Failure.unavailable }
        guard let url, let address = Address(url.absoluteString), !address.isPrivate else { throw Failure.refused }
        return address
    }

    static func mime(firstBytes data: Data) -> String? {
        mimes.first { (try? ChatFilePolicy.validateContent(data: data, mime: $0, isImage: true)) != nil }
    }

    private static func request(_ address: Address) -> URLRequest {
        var request = URLRequest(url: address.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        request.setValue(mimes.joined(separator: ", "), forHTTPHeaderField: "Accept")
        return request
    }

    /// Fetches the picture at `address`, without cookies, credentials, a Referer or a cache.
    /// Throws a `Failure`, or `CancellationError`. `protocolClasses` lets a test or the mock
    /// answer instead of the network.
    public static func load(_ address: Address, protocolClasses: [AnyClass]? = nil) async throws -> Picture {
        guard !address.isPrivate else { throw Failure.refused }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        if let protocolClasses { configuration.protocolClasses = protocolClasses }

        let (outcome, continuation) = AsyncThrowingStream<Picture, Error>.makeStream()
        let session = URLSession(configuration: configuration, delegate: Loader(continuation), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: request(address)).resume()
        for try await picture in outcome { return picture }
        throw CancellationError()
    }

    /// Follows the redirects and collects the bytes of one fetch, and ends it at the first
    /// thing that is not allowed. The session calls it on its own serial queue.
    private final class Loader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let outcome: AsyncThrowingStream<Picture, Error>.Continuation
        private var data = Data()
        private var mime: String?
        private var redirects = 0

        init(_ outcome: AsyncThrowingStream<Picture, Error>.Continuation) { self.outcome = outcome }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            redirects += 1
            do {
                // A request of our own: the proposed one may carry a Referer.
                completionHandler(ChatWebImage.request(try ChatWebImage.redirect(to: request.url, hop: redirects)))
            } catch {
                outcome.finish(throwing: error)
                completionHandler(nil)
                task.cancel()
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if (response as? HTTPURLResponse)?.statusCode != 200 {
                outcome.finish(throwing: Failure.unavailable)
            } else if response.expectedContentLength > Int64(maxBytes) {
                outcome.finish(throwing: Failure.tooLarge)
            } else {
                return completionHandler(.allow)
            }
            completionHandler(.cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            guard data.count + chunk.count <= maxBytes else {
                outcome.finish(throwing: Failure.tooLarge)
                return dataTask.cancel()
            }
            data.append(chunk)
            guard mime == nil, data.count >= 12 else { return }
            mime = ChatWebImage.mime(firstBytes: data)
            if mime == nil {
                outcome.finish(throwing: Failure.notPicture)
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                outcome.finish(throwing: (error as? URLError)?.code == .timedOut ? Failure.timedOut : Failure.unavailable)
            } else if let mime {
                outcome.yield(Picture(data: data, mime: mime))
                outcome.finish()
            } else {
                outcome.finish(throwing: Failure.notPicture)
            }
        }
    }
}
