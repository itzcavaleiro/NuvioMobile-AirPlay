import Foundation
import Network
import ComposeApp

/// Serves one stream to the AirPlay TV over the local network.
///
/// With native AirPlay the TV fetches the stream URL itself, without the request headers the add-on
/// asked for and from its own address. Links that need either (debrid links bound to the phone, streams
/// behind a Referer, local add-on servers) fail on the TV. The relay listens on the phone's Wi-Fi address,
/// fetches the stream with the phone's headers, and passes it through, Range requests included. HLS
/// playlists are rewritten so their segments and keys come through the relay too.
///
/// With a converter it serves the converter's HLS stream (`/<token>/hls/...`) instead of passing the source through.
///
/// Every path starts with a random token, so other devices on the network cannot use the relay.
final class AirPlayRelay {
    private let source: URL
    private let headers: [String: String]
    private let converter: AirPlayHlsConverter?
    private let token = UUID().uuidString.lowercased()
    private let queue = DispatchQueue(label: "com.nuvio.airplay.relay")
    private var listener: NWListener?
    private var exchanges: [ObjectIdentifier: RelayExchange] = [:]
    private var baseUrl: URL?

    init(source: URL, headers: [String: String], converter: AirPlayHlsConverter? = nil) {
        self.source = source
        self.headers = headers
        self.converter = converter
    }

    /// Starts listening and calls back on the main queue with the URL the TV should open, or nil when the
    /// phone has no Wi-Fi address or the listener cannot start.
    func start(completion: @escaping (URL?) -> Void) {
        guard let address = Self.wifiAddress() else {
            InAppLogBridge.shared.warn(tag: "AirPlay", message: "relay: the phone has no Wi-Fi address")
            DispatchQueue.main.async { completion(nil) }
            return
        }
        let listener: NWListener
        do {
            listener = try NWListener(using: .tcp, on: .any)
        } catch {
            InAppLogBridge.shared.warn(tag: "AirPlay", message: "relay: listener failed: \(error)")
            DispatchQueue.main.async { completion(nil) }
            return
        }
        self.listener = listener
        var reported = false
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, !reported else { return }
            switch state {
            case .ready:
                reported = true
                guard let port = listener?.port?.rawValue else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                let base = URL(string: "http://\(address):\(port)/\(self.token)")!
                self.baseUrl = base
                let name = Self.pathName(for: self.source)
                InAppLogBridge.shared.info(tag: "AirPlay", message: "relay listening on the local network, port \(port)")
                let entry = self.converter != nil
                    ? base.appendingPathComponent("hls").appendingPathComponent("master.m3u8")
                    : base.appendingPathComponent("s").appendingPathComponent(name)
                DispatchQueue.main.async { completion(entry) }
            case .failed(let error):
                reported = true
                InAppLogBridge.shared.warn(tag: "AirPlay", message: "relay: listener failed: \(error)")
                DispatchQueue.main.async { completion(nil) }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    func stop() {
        converter?.close()
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            exchanges.values.forEach { $0.cancel() }
            exchanges.removeAll()
        }
    }

    // MARK: Requests

    private func accept(_ connection: NWConnection) {
        let exchange = RelayExchange(
            connection: connection,
            queue: queue,
            headers: headers,
            resolve: { [weak self] path in self?.upstream(forPath: path) },
            relayUrl: { [weak self] url in self?.relayUrl(for: url) },
            converted: { [weak self] path in self?.convertedResponder(forPath: path) }
        )
        let id = ObjectIdentifier(exchange)
        exchanges[id] = exchange
        exchange.onFinish = { [weak self] in self?.exchanges[id] = nil }
        exchange.start()
    }

    /// The upstream URL for a relay path: `/<token>/s/<name>` is the stream itself and
    /// `/<token>/u/<base64url>/<name>` is a URL a rewritten playlist pointed at.
    private func upstream(forPath path: String) -> URL? {
        let parts = path.split(separator: "?", maxSplits: 1).first?.split(separator: "/").map(String.init) ?? []
        guard parts.count >= 2, parts[0] == token else { return nil }
        switch parts[1] {
        case "s":
            return source
        case "u":
            guard parts.count >= 3, let url = Self.decode(parts[2]),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            return url
        default:
            return nil
        }
    }

    /// For `/<token>/hls/<path>`, a function that makes the converter's answer (it blocks while it reads).
    private func convertedResponder(forPath path: String) -> (() -> AirPlayHlsConverter.Response)? {
        guard let converter else { return nil }
        let clean = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let prefix = "/\(token)/hls/"
        guard clean.hasPrefix(prefix) else { return nil }
        let subpath = String(clean.dropFirst(prefix.count))
        return { converter.response(for: subpath) }
    }

    private func relayUrl(for upstream: URL) -> URL? {
        guard let baseUrl else { return nil }
        if upstream == source { return baseUrl.appendingPathComponent("s").appendingPathComponent(Self.pathName(for: upstream)) }
        return baseUrl
            .appendingPathComponent("u")
            .appendingPathComponent(Self.encode(upstream))
            .appendingPathComponent(Self.pathName(for: upstream))
    }

    // MARK: Helpers

    /// Keeps the file name, so the TV can tell an `.m3u8` from an `.mp4` before it reads the headers.
    private static func pathName(for url: URL) -> String {
        let name = url.lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = String(name.unicodeScalars.filter { allowed.contains($0) })
        return cleaned.isEmpty || cleaned == "/" ? "media" : cleaned
    }

    private static func encode(_ url: URL) -> String {
        Data(url.absoluteString.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ value: String) -> URL? {
        var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        guard let data = Data(base64Encoded: base64), let string = String(data: data, encoding: .utf8) else { return nil }
        return URL(string: string)
    }

    /// The phone's IPv4 address on Wi-Fi (or on a wired adapter), which the TV can reach.
    private static func wifiAddress() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var fallback: String?
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: interface.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if name == "en0" { return ip }
            if name.hasPrefix("en"), fallback == nil { fallback = ip }
        }
        return fallback
    }
}

// MARK: - One request

/// One HTTP request from the TV: reads it, fetches the upstream URL and streams the answer back.
private final class RelayExchange: NSObject, URLSessionDataDelegate {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let headers: [String: String]
    private let resolve: (String) -> URL?
    private let relayUrl: (URL) -> URL?
    private let converted: (String) -> (() -> AirPlayHlsConverter.Response)?
    var onFinish: (() -> Void)?

    private var requestData = Data()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var isHead = false
    private var buffersPlaylist = false
    private var playlist = Data()
    private var playlistStatus = 200
    private var headSent = false
    private var pendingBytes = 0
    private var isSuspended = false
    private var isFinished = false

    private static let maxRequestBytes = 16 * 1024
    private static let suspendAboveBytes = 8 * 1024 * 1024
    private static let resumeBelowBytes = 2 * 1024 * 1024

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        headers: [String: String],
        resolve: @escaping (String) -> URL?,
        relayUrl: @escaping (URL) -> URL?,
        converted: @escaping (String) -> (() -> AirPlayHlsConverter.Response)?
    ) {
        self.connection = connection
        self.queue = queue
        self.headers = headers
        self.resolve = resolve
        self.relayUrl = relayUrl
        self.converted = converted
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        receiveRequest()
    }

    func cancel() {
        connection.cancel()
        finish()
    }

    private func receiveRequest() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestBytes) { [weak self] data, _, isComplete, error in
            guard let self, !self.isFinished else { return }
            if let data { self.requestData.append(data) }
            if let end = self.requestData.range(of: Data("\r\n\r\n".utf8)) {
                self.handleRequest(String(decoding: self.requestData[..<end.lowerBound], as: UTF8.self))
            } else if error != nil || isComplete || self.requestData.count >= Self.maxRequestBytes {
                self.cancel()
            } else {
                self.receiveRequest()
            }
        }
    }

    private func handleRequest(_ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ").map(String.init) ?? []
        guard requestLine.count >= 2, requestLine[0] == "GET" || requestLine[0] == "HEAD" else {
            respond(status: 405)
            return
        }
        isHead = requestLine[0] == "HEAD"
        if let responder = converted(requestLine[1]) {
            // The converter reads the source over the network; keep that off the relay's queue.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let response = responder()
                guard let self else { return }
                self.queue.async { self.sendLocal(response) }
            }
            return
        }
        guard let upstream = resolve(requestLine[1]) else {
            respond(status: 404)
            return
        }
        let range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .map { String($0.dropFirst("range:".count)).trimmingCharacters(in: .whitespaces) }

        var request = URLRequest(url: upstream, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = isHead ? "HEAD" : "GET"
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        // Byte counts must match what the TV asked for, so no transparent decompression.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }

        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: delegateQueue)
        self.session = session
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        let type = (http?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        buffersPlaylist = (200..<300).contains(status) && !isHead &&
            (type.contains("mpegurl") || response.url?.pathExtension.lowercased() == "m3u8")
        if buffersPlaylist {
            playlistStatus = status
        } else {
            var fields: [String: String] = ["Accept-Ranges": "bytes"]
            for name in ["Content-Type", "Content-Length", "Content-Range", "Last-Modified", "ETag"] {
                if let value = http?.value(forHTTPHeaderField: name) { fields[name] = value }
            }
            sendHead(status: status, fields: fields)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if buffersPlaylist {
            playlist.append(data)
        } else {
            send(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            if (error as NSError).code != NSURLErrorCancelled {
                InAppLogBridge.shared.warn(tag: "AirPlay", message: "relay: upstream request failed: \(Self.describe(error))")
            }
            if headSent { close() } else { respond(status: 502) }
            return
        }
        if buffersPlaylist {
            let base = task.response?.url ?? task.originalRequest?.url
            let text = String(decoding: playlist, as: UTF8.self)
            let body = Data(rewritePlaylist(text, base: base).utf8)
            sendHead(status: playlistStatus, fields: [
                "Content-Type": "application/vnd.apple.mpegurl",
                "Content-Length": String(body.count),
            ])
            send(body)
        }
        close()
    }

    // MARK: Playlist rewriting

    /// Points every URI in an HLS playlist (segments, variant playlists, keys, maps) at the relay.
    private func rewritePlaylist(_ text: String, base: URL?) -> String {
        func mapped(_ reference: String) -> String {
            guard let absolute = URL(string: reference, relativeTo: base)?.absoluteURL,
                  let scheme = absolute.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let relayed = relayUrl(absolute) else { return reference }
            return relayed.absoluteString
        }
        let uriAttribute = try? NSRegularExpression(pattern: "URI=\"([^\"]+)\"")
        return text.components(separatedBy: .newlines).map { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return line }
            if trimmed.hasPrefix("#") {
                guard let uriAttribute else { return line }
                var result = line
                let matches = uriAttribute.matches(in: line, range: NSRange(line.startIndex..., in: line)).reversed()
                for match in matches {
                    guard let range = Range(match.range(at: 1), in: result) else { continue }
                    result.replaceSubrange(range, with: mapped(String(result[range])))
                }
                return result
            }
            return mapped(trimmed)
        }.joined(separator: "\n")
    }

    // MARK: Sending

    private func sendLocal(_ response: AirPlayHlsConverter.Response) {
        guard !isFinished else { return }
        sendHead(status: response.status, fields: [
            "Content-Type": response.contentType,
            "Content-Length": String(response.body.count),
        ])
        if !isHead { send(response.body) }
        close()
    }

    private func respond(status: Int) {
        sendHead(status: status, fields: ["Content-Length": "0"])
        close()
    }

    private func sendHead(status: Int, fields: [String: String]) {
        guard !headSent else { return }
        headSent = true
        var head = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status).capitalized)\r\n"
        fields.forEach { head += "\($0.key): \($0.value)\r\n" }
        head += "Connection: close\r\n\r\n"
        send(Data(head.utf8))
    }

    private func send(_ data: Data) {
        guard !isFinished, !data.isEmpty else { return }
        pendingBytes += data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pendingBytes -= data.count
            if error != nil {
                self.cancel()
            } else if self.isSuspended, self.pendingBytes < Self.resumeBelowBytes {
                self.isSuspended = false
                self.task?.resume()
            }
        })
        // The TV reads slower than the network delivers; hold the download instead of buffering it all.
        if !isSuspended, pendingBytes > Self.suspendAboveBytes {
            isSuspended = true
            task?.suspend()
        }
    }

    private func close() {
        guard !isFinished else { return }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }

    private func finish() {
        guard !isFinished else { return }
        isFinished = true
        task?.cancel()
        session?.invalidateAndCancel()
        session = nil
        onFinish?()
        onFinish = nil
    }

    static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }
}
