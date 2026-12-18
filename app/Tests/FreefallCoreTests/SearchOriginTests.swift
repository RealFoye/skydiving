import Foundation
import Testing
@testable import FreefallCore

@Suite struct SearchOriginTests {
    @Test func exactPublicHTTPSAndNoCredentialOrSessionURLs() {
        #expect(SearchOrigin.page("https://WWW.School.edu.cn:443/Admissions/index.html")?.absoluteString == "https://www.school.edu.cn/Admissions/index.html")
        var userInfo = URLComponents(string: "https://school.edu/")!
        userInfo.user = "fixture"
        userInfo.password = "test-only"
        var misleading = URLComponents(string: "https://another.edu/")!
        misleading.user = "school.edu"
        for url in ["http://school.edu", "file:///tmp/a", "https://site.local", userInfo.string!,
                    "https://school.edu:444/", "https://school.edu/#section", "https://school.edu/?token=1",
                    "https://school.edu/path?q=hello", "https://school.edu/a/../search", "https://school.edu/%2e%2e/",
                    "https://school.edu/login", "https://school.edu/a/secret", "https://school.edu/auth/token",
                    "https://127.0.0.1/", "https://localhost", "https://0x7f000001/", "https://0177.0.0.1/",
                    "https://2130706433", "https://[::1]/", "https://[::ffff:192.168.1.1]", "https://intranet/",
                    "https://192.168.1.1.nip.io/", "https://s.internal/", "https://s.example.org/",
                    misleading.string!, "https://site.edu\\@other.edu/", "https://www.baidu.com/",
                    "https://google.com", "https://foo.bing.com", "https://a.xn--fiqs8s/", "https://a.中国/",
                    "https://school.edu/\u{202E}fake", "https://school.edu/has space"] {
            #expect(SearchOrigin.page(url) == nil, "\(url)")
        }
    }

    @Test func rejectNonGlobalDNSAnswersIncludingIPv6AndMappedAddresses() {
        for bytes: [UInt8] in [[0,0,0,0],[10,3,4,5],[100,64,1,1],[127,0,0,1],[169,254,169,254],[172,31,0,1],
                               [192,168,1,2],[192,0,2,1],[198,18,0,1],[198,51,100,11],[203,0,113,2],[224,1,1,1],
                               [255,255,255,255],[1,2,3],Array(repeating: 0, count: 16)] {
            #expect(!SearchOrigin.publicIP(bytes), "\(bytes)")
        }
        for prefix: [UInt8] in [[0xfd,0],[0xfe,0x80],[0xff,0x02],[0x20,0x02],[0x20,1,0xd,0xb8]] {
            #expect(!SearchOrigin.publicIP(prefix + Array(repeating: 0, count: 16 - prefix.count)))
        }
        #expect(SearchOrigin.publicIP([8,8,8,8]))
        #expect(SearchOrigin.publicIP([0x26,0x06] + Array(repeating: 0, count: 14)))
    }

    @Test func sameHostOnlyAndOneQueryValue() throws {
        let source = try #require(SearchOrigin.page("https://school.edu.cn/students/"))
        let form = try #require(SearchOrigin.form("search.aspx", from: source, name: "Keyword"))
        let full = try #require(SearchOrigin.query("C++ & a=1 #甲", form: form))
        #expect(full.absoluteString == "https://school.edu.cn/students/search.aspx?Keyword=C%2B%2B%20%26%20a%3D1%20%23%E7%94%B2")
        for path in ["//school.edu.cn/search", "https://school.edu.cn.evil.org/search", "/search?site=evil", "/logout",
                     "/api/delete", "https://www.baidu.com/s", "https://news.school.edu.cn/search", "/go", "javascript:alert(1)",
                     "https://school.edu.cn:8443/search", "/admin/search", "/../search", "/search#send", "/a%2fsearch"] {
            #expect(SearchOrigin.form(path, from: source, name: "q") == nil, "\(path)")
        }
        #expect(SearchOrigin.form("/search", from: source, name: "url") == nil)
    }
}
