import Foundation
import FreefallCore
#if canImport(Darwin)
import Darwin
#elseif canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// System curl receives the approved HTTPS URL and a checked, fixed address
/// through a private pipe. No shell, inherited settings or URL in argv.
/// All user authorization and state transitions run on the main queue.
public final class SearchHTTP: @unchecked Sendable {
    private let request: SearchRun.Request
    private var ready: (() -> Bool)?
    private var completion: ((SearchResponse?) -> Void)?
    private var started = false
    private var process: Process?

    public init(request: SearchRun.Request) { self.request = request }

    static let arguments = [
        "--disable", "--silent", "--globoff", "--proto", "=https", "--noproxy", "*",
        "--no-netrc", "--no-location", "--max-redirs", "0", "--retry", "0",
        "--http1.1", "--tlsv1.2", "--connect-timeout", "7", "--max-time", "14",
        "--max-filesize", String(SearchPage.byteLimit), "--include",
        "--header", "Accept: text/html", "--header", "Accept-Encoding: identity", "--config", "-"
    ]

    /// Only the two known fields are possible. A term is encoded before
    /// this layer and can never terminate a quoted value or set an option.
    static func input(_ url: URL, address: [UInt8]) -> Data? {
        let raw = url.absoluteString
        guard address.count == 4, SearchOrigin.publicIP(address),
              url.scheme == "https", let host = url.host, SearchOrigin.publicHost(host),
              raw.hasPrefix("https://\(host)/"), raw.utf8.count < 3072,
              raw.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                   (48...57).contains($0) || [45, 46, 47, 58, 61, 63, 95, 126, 37].contains($0) }),
              !raw.dropFirst(8).contains(":"), !raw.contains("//.") else { return nil }
        let ip = address.map(String.init).joined(separator: ".")
        return Data("resolve = \"\(host):443:\(ip)\"\nurl = \"\(raw)\"\n".utf8)
    }

    /// Preflight all DNS answers, including IPv6. A mixed public/private
    /// answer, an unknown address family or an unavailable resolver fails.
    private static func publicDNS(_ host: String) -> [UInt8]? {
        guard SearchOrigin.publicHost(host) else { return nil }
        #if canImport(Darwin)
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, nil, &list) == 0, let head = list else { return nil }
        defer { freeaddrinfo(head) }
        var entry: UnsafeMutablePointer<addrinfo>? = head
        var selected: [UInt8]?
        var count = 0
        while let item = entry {
            count += 1
            let info = item.pointee
            guard count <= 64, let address = info.ai_addr else { return nil }
            let bytes: [UInt8]
            switch info.ai_family {
            case AF_INET:
                guard Int(info.ai_addrlen) >= MemoryLayout<sockaddr_in>.size else { return nil }
                var ip = UnsafeRawPointer(address).load(as: sockaddr_in.self).sin_addr
                bytes = withUnsafeBytes(of: &ip) { Array($0) }
                if selected == nil { selected = bytes }
            case AF_INET6:
                guard Int(info.ai_addrlen) >= MemoryLayout<sockaddr_in6>.size else { return nil }
                var ip = UnsafeRawPointer(address).load(as: sockaddr_in6.self).sin6_addr
                bytes = withUnsafeBytes(of: &ip) { Array($0) }
            default: return nil
            }
            guard SearchOrigin.publicIP(bytes) else { return nil }
            entry = info.ai_next
        }
        return selected
        #else
        return nil
        #endif
    }

    public func start(permitted: @escaping () -> Bool, checkSource: @escaping () -> Bool, done: @escaping (SearchResponse?) -> Void) {
        guard !started else { return }
        started = true
        ready = permitted
        completion = done
        guard permitted(), let host = request.url.host, request.url.scheme == "https" else { finish(nil); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 17) { [weak self] in self?.finish(nil) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let address = Self.publicDNS(host), checkSource() else {
                DispatchQueue.main.async { [weak self] in self?.finish(nil) }
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.completion != nil else { return }
                guard self.ready?() == true, let input = Self.input(self.request.url, address: address)
                else { self.finish(nil); return }
                self.begin(input)
            }
        }
    }

    private func begin(_ input: Data) {
        let job = Process(), config = Pipe(), output = Pipe()
        job.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        job.arguments = Self.arguments
        job.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        job.standardInput = config.fileHandleForReading
        job.standardOutput = output
        job.standardError = FileHandle.nullDevice
        do {
            // Fits an empty pipe. Close the writer before starting, so
            // cancellation or early child exit cannot race a config write.
            try config.fileHandleForWriting.write(contentsOf: input)
            try config.fileHandleForWriting.close()
            guard ready?() == true else { finish(nil); return }
            try job.run()
        } catch {
            finish(nil)
            return
        }
        process = job
        let expected = request.url
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.collect(job, output.fileHandleForReading, url: expected)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === job else { return }
                self.finish(self.ready?() == true ? result : nil)
            }
        }
    }

    static func collect(_ job: Process, _ stream: FileHandle, url: URL) -> SearchResponse? {
        var bytes = Data()
        let limit = SearchPage.byteLimit + 32768
        do {
            while let chunk = try stream.read(upToCount: 32768), !chunk.isEmpty {
                guard chunk.count <= limit - bytes.count else { throw URLError(.dataLengthExceedsMaximum) }
                bytes.append(chunk)
            }
        } catch {
            if job.isRunning { job.terminate() }
            try? stream.close()
            job.waitUntilExit()
            return nil
        }
        job.waitUntilExit()
        guard job.terminationReason == .exit, job.terminationStatus == 0 else { return nil }
        return parse(bytes, expected: url)
    }

    public func cancel() {
        started = true
        completion = nil
        ready = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    private func finish(_ result: SearchResponse?) {
        guard let done = completion else { return }
        cancel()
        done(result)
    }

    static func parse(_ bytes: Data, expected: URL) -> SearchResponse? {
        guard let split = bytes.range(of: Data("\r\n\r\n".utf8)), split.upperBound <= 32768,
              let raw = String(data: bytes[..<split.lowerBound], encoding: .ascii) else { return nil }
        var lines = raw.components(separatedBy: "\r\n")[...]
        guard let status = lines.popFirst(), status == "HTTP/1.1 200" || status.hasPrefix("HTTP/1.1 200 ") else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line[..<colon].utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                      (48...57).contains($0) || $0 == 45 || $0 == 95 }),
                  !line.utf8.contains(where: { $0 < 32 && $0 != 9 }) else { return nil }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
            if ["location", "refresh", "content-disposition", "www-authenticate", "proxy-authenticate", "content-range"].contains(key) {
                return nil
            }
            if ["content-type", "content-length", "content-encoding", "transfer-encoding"].contains(key) {
                guard headers.updateValue(value, forKey: key) == nil else { return nil }
            }
        }
        let body = Data(bytes[split.upperBound...])
        guard !body.isEmpty, body.count <= SearchPage.byteLimit,
              let mime = headers["content-type"],
              ["text/html", "text/html;charset=utf8", "text/html;charset=utf-8", "text/html;charset=\"utf-8\""]
                .contains(mime.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ";")),
              headers["content-encoding"] ?? "identity" == "identity",
              headers["transfer-encoding"] ?? "chunked" == "chunked",
              headers["content-length"] == nil || (headers["transfer-encoding"] == nil && headers["content-length"] == String(body.count)),
              let response = HTTPURLResponse(url: expected, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
        else { return nil }
        return checked(response, data: body, expected: expected)
    }

    static func checked(_ response: HTTPURLResponse, data: Data, expected: URL) -> SearchResponse? {
        guard let url = response.url, let mime = response.mimeType,
              response.expectedContentLength <= Int64(SearchPage.byteLimit),
              response.value(forHTTPHeaderField: "Location") == nil,
              response.value(forHTTPHeaderField: "Refresh") == nil,
              response.value(forHTTPHeaderField: "Content-Disposition") == nil,
              response.value(forHTTPHeaderField: "WWW-Authenticate") == nil else { return nil }
        let body = SearchResponse(url: url, status: response.statusCode, mime: mime, charset: response.textEncodingName, data: data)
        return body.acceptable(for: expected) ? body : nil
    }


}
