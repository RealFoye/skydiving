import Foundation

/// The app shows these URLs and terms before starting. Only this immutable
/// approval can issue requests. No code path accepts a URL from result text.
public struct SearchRun: Sendable {
    public struct Request: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let url: URL
        public let index: Int?
        public let term: String?
    }
    public struct Hit: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let index: Int
        public let query: String
        public let source: URL
        public let title: String
        public let excerpt: String
    }
    public struct Document: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let body: String
        public let output: SearchPlan.Output
    }
    public enum Failure: Equatable, Sendable {
        case changed, request, form, result, document
    }
    public enum Phase: Equatable, Sendable {
        case ready, loading(Request), review, writing(UUID), saved, failed(Failure), cancelled
    }

    public let plan: SearchPlan
    public private(set) var hits: [Hit] = []
    public private(set) var phase: Phase = .ready
    private var form: SearchForm?

    public init?(authorising plan: SearchPlan, intent: SearchIntent, chosePublic: Bool) {
        guard intent.permits(plan, chosePublic: chosePublic), let source = plan.source else { return nil }
        self.plan = plan
        if plan.destination != .site {
            form = SearchForm(endpoint: source, field: plan.destination == .baidu ? "wd" : "q")
        }
    }

    public mutating func next(current: SearchPlan) -> Request? {
        guard phase == .ready else { return nil }
        guard plan.identical(to: current), let source = plan.source, hits.count < plan.queries.count else {
            phase = .failed(.changed)
            return nil
        }
        let request: Request
        if let form {
            let term = plan.queries[hits.count]
            guard let url = SearchOrigin.query(term, form: form), url.host == source.host else {
                phase = .failed(.changed)
                return nil
            }
            request = Request(id: UUID(), url: url, index: hits.count, term: term)
        } else {
            guard plan.destination == .site, hits.isEmpty else { phase = .failed(.changed); return nil }
            request = Request(id: UUID(), url: source, index: nil, term: nil)
        }
        phase = .loading(request)
        return request
    }

    /// A stale callback is ignored. A response to the current request with
    /// the wrong metadata or no independently verifiable result is terminal.
    public mutating func finish(_ request: Request, response: SearchResponse?, current: SearchPlan) {
        guard phase == .loading(request) else { return }
        guard plan.identical(to: current) else { phase = .failed(.changed); return }
        guard let response, response.acceptable(for: request.url), let page = SearchPage(data: response.data) else {
            phase = .failed(.request)
            return
        }
        if let index = request.index, let term = request.term {
            guard index == hits.count, term.utf8.elementsEqual(plan.queries[index].utf8),
                  let item = page.firstResult(for: term, source: request.url, onSite: plan.destination == .site) else {
                phase = .failed(.result)
                return
            }
            hits.append(Hit(id: request.id, index: index, query: term, source: request.url, title: item.title, excerpt: item.excerpt))
        } else {
            guard form == nil, let field = page.form(on: request.url) else { phase = .failed(.form); return }
            form = field
        }
        phase = hits.count == plan.queries.count ? .review : .ready
    }

    public var initialDraft: String? {
        guard phase == .review, plan.output != .read, hits.count == plan.queries.count else { return nil }
        return hits.map { item in
            "\(item.index + 1). \(item.query)\n\(item.title)\n\(item.excerpt)\n" +
            tr("检索来源", "Search source") + " · " + item.source.absoluteString
        }.joined(separator: "\n\n")
    }

    public static func writable(_ body: String) -> Bool {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, body.utf8.count <= 64 * 1024 else { return false }
        return body.unicodeScalars.allSatisfy { scalar in
            scalar == "\n" || scalar == "\t" || ![.control, .format].contains(scalar.properties.generalCategory)
        }
    }

    /// A write is a second, explicit consent on the complete edited draft.
    /// Neither a double click nor an uncertain readback can obtain it twice.
    public mutating func claim(body: String, current: SearchPlan) -> Document? {
        guard phase == .review, plan.output != .read, Self.writable(body) else { return nil }
        guard plan.identical(to: current) else { phase = .failed(.changed); return nil }
        let document = Document(id: UUID(), body: body, output: plan.output)
        phase = .writing(document.id)
        return document
    }
    public mutating func finishDocument(id: UUID, verified: Bool) {
        guard phase == .writing(id) else { return }
        phase = verified ? .saved : .failed(.document)
    }
    public mutating func cancel() {
        switch phase {
        case .failed, .saved, .cancelled: return
        case .ready, .loading, .review, .writing: phase = .cancelled
        }
    }
}

public struct SearchResponse: Sendable {
    public let url: URL
    public let status: Int
    public let mime: String
    public let charset: String?
    public let data: Data
    public let redirectedOrDownload: Bool

    public init(url: URL, status: Int, mime: String, charset: String?, data: Data, redirectedOrDownload: Bool = false) {
        self.url = url
        self.status = status
        self.mime = mime
        self.charset = charset
        self.data = data
        self.redirectedOrDownload = redirectedOrDownload
    }

    public func acceptable(for approved: URL) -> Bool {
        url.absoluteString.utf8.elementsEqual(approved.absoluteString.utf8) && url.scheme == "https" && status == 200 &&
        mime.lowercased() == "text/html" && !redirectedOrDownload &&
        (charset == nil || ["utf8", "utf-8"].contains(charset?.lowercased() ?? "")) &&
        data.count <= SearchPage.byteLimit
    }
}
