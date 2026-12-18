import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Only examine configuration and synthetic responses. No network or DNS.
@Suite struct SearchHTTPTests {
    let url = URL(string: "https://school.edu/search?q=Mars")!

    @Test func noCredentialsCookiesOrCacheAndGETOnly() throws {
        let args = SearchHTTP.arguments
        #expect(args.first == "--disable")
        #expect(args.suffix(2) == ["--config", "-"])
        #expect(args.contains("--no-netrc") && args.contains("--no-location"))
        #expect(args.contains("--noproxy") && args.contains("--globoff"))
        for header in ["Cookie", "Authorization", "Referer", "Origin", "Proxy-Authorization",
                       "--cookie", "--data", "--user", "--request", "--insecure", "Mars", "school.edu"] {
            #expect(!args.joined(separator: " ").contains(header))
        }
        let input = try #require(SearchHTTP.input(url, address: [93, 184, 216, 34]))
        #expect(String(decoding: input, as: UTF8.self) ==
                "resolve = \"school.edu:443:93.184.216.34\"\nurl = \"https://school.edu/search?q=Mars\"\n")
        for bytes: [UInt8] in [[127, 0, 0, 1], [0], [10, 0, 0, 1], [192, 168, 1, 22]] {
            #expect(SearchHTTP.input(url, address: bytes) == nil)
        }
        var withUser = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        withUser.user = "fixture"
        let credentialURL = try #require(withUser.url)
        for raw in ["http://school.edu/", "https://school.edu:8888/", credentialURL.absoluteString, "https://localhost/"] {
            let other = try #require(URL(string: raw))
            #expect(SearchHTTP.input(other, address: [93, 184, 216, 34]) == nil)
        }
    }

    @Test func boundedSingleHTTPResponseRejectsAmbiguousFraming() {
        func read(_ lines: String, status: String = "200 OK") -> SearchResponse? {
            let raw = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=UTF-8\r\n\(lines)\r\n\r\nhello"
            return SearchHTTP.parse(Data(raw.utf8), expected: url)
        }
        #expect(read("Content-Length: 5")?.data == Data("hello".utf8))
        #expect(read("Transfer-Encoding: chunked") != nil)
        #expect(read("Content-Length: 5", status: "302 Redirect") == nil)
        for bad in ["Content-Length: 4", "Content-Type: text/html", "Transfer-Encoding: unsupported",
                    "Content-Length: 5\r\nTransfer-Encoding: chunked", "Content-Encoding: gzip", "Refresh: 0",
                    "Location: /search", "Content-Disposition: inline", "Bad : header", "Content-Range: bytes 0-1/2",
                    "Content-Length: 5\r\nContent-Length: 5", "X: " + String(repeating: "a", count: 33000)] {
            #expect(read(bad) == nil)
        }
    }

    @Test func rejectRedirectDownloadWrongEncodingAndOversizedBodies() throws {
        let data = Data("abc".utf8)
        let good = ["Content-Type": "text/html; charset=utf-8"]
        func reply(_ headers: [String: String], status: Int = 200) throws -> HTTPURLResponse {
            try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
        }
        let normal = try reply(good)
        #expect(SearchHTTP.checked(normal, data: data, expected: url) != nil)
        #expect(SearchHTTP.checked(normal, data: Data(repeating: 65, count: SearchPage.byteLimit + 1), expected: url) == nil)
        for (key, value) in ["Content-Disposition": "attachment", "Refresh": "0", "Location": "https://other.org/",
                             "Content-Type": "application/pdf", "WWW-Authenticate": "Basic", "Content-Length": "65536000"] {
            let http = try reply(good.merging([key: value]) { _, new in new })
            #expect(SearchHTTP.checked(http, data: data, expected: url) == nil, "\(key)")
        }
        let redirect = try reply(good, status: 302)
        #expect(SearchHTTP.checked(redirect, data: data, expected: url) == nil)
    }

    @Test func cancelledBeforeResumeOrLostConsentCanNeverStartARequest() throws {
        let plan = SearchPlan(destination: .baidu, queries: ["Mars"])
        var run = try #require(SearchRun(authorising: plan, intent: SearchIntent(plan: plan), chosePublic: false))
        let next = run.next(current: plan)
        let request = try #require(next)
        var replies = 0
        let suspended = SearchHTTP(request: request)
        suspended.cancel()
        suspended.start(permitted: { Issue.record("Cancelled"); return false }, checkSource: { false }) { _ in replies += 1 }
        #expect(replies == 0)
        let denied = SearchHTTP(request: request)
        denied.start(permitted: { false }, checkSource: { Issue.record("No source inspection"); return false }) { reply in
            #expect(reply == nil)
            replies += 1
        }
        #expect(replies == 1)
    }
}
