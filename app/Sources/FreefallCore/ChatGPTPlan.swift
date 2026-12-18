import Foundation

/// "Use my ChatGPT plan": the brain plans through the Codex CLI the user
/// installed and signed in with (`codex login`). Pure logic here, so it is
/// testable: where to look for `codex`, and how to read `codex login status`.
///
/// The GUI can fetch a verified helper on request. Skydiving never opens Codex
/// credential files: it only runs the CLI. The status output is reduced to a
/// category and thrown away (with an API key sign-in it contains a masked key).
public enum ChatGPTPlan {
    /// The name in the provider list (BrainLaunch.providers) and in UserDefaults.
    public static let providerName = "ChatGPT plan"

    /// The one line shown next to the option.
    public static var explainer: String {
        tr("用 ChatGPT 订阅规划任务。通过官方网页登录，无需 API 密钥。Skydiving 不读取登录凭据。",
           "Use your plan through Codex. Sign in using your browser without an API key. Skydiving never reads your Codex sign-in.")
    }

    public enum SignIn: Equatable, Sendable {
        case unchecked, missing, chatgpt, apiKey, signedOut, unknown, downloadFailed, failed

        /// One plain sentence for Settings and onboarding.
        public var summary: String {
            switch self {
            case .unchecked: return tr("正在检查登录状态", "Checking sign-in")
            case .missing: return tr("点击登录，首次下载官方组件（约 120 MB）。", "Sign in to download the official component (about 120 MB).")
            case .chatgpt: return tr("已登录 ChatGPT，使用 Codex 额度。", "Signed in to ChatGPT. Uses your Codex allowance.")
            case .apiKey: return tr("当前使用 API 密钥，可另行登录订阅。", "An API key is active. Sign in separately for your plan.")
            case .signedOut: return tr("登录后可使用订阅额度。", "Sign in to use your plan.")
            case .unknown: return tr("暂时无法检查账号。", "Cannot check sign-in right now.")
            case .downloadFailed: return tr("下载或校验失败，请检查网络和磁盘后重试。", "Download or verification failed. Check your network and disk.")
            case .failed: return tr("未完成登录，请重试。", "Sign-in did not finish. Try again.")
            }
        }

        public static func fromHelper(_ code: Int32) -> SignIn {
            switch code {
            case 0: return .chatgpt
            case 2: return .missing
            case 3: return .apiKey
            case 4: return .signedOut
            case 6: return .downloadFailed
            default: return .failed
            }
        }

        /// The option can be turned on only with a ChatGPT sign-in.
        public var usable: Bool { self == .chatgpt }
    }

    /// The usual install folders, searched before PATH so an earlier PATH
    /// folder cannot shadow a normal install. Kept in step with
    /// `_candidate_dirs` in src/freefall/providers/chatgpt.py.
    public static func candidateDirectories(home: String, nvmBins: [String] = []) -> [String] {
        ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin",
         "\(home)/.bun/bin", "\(home)/.volta/bin", "\(home)/.cargo/bin"] + nvmBins.sorted(by: >)
    }

    /// PATH folders that may be searched: absolute only. Empty, relative and
    /// current-folder entries are skipped, so PATH=. never runs ./codex.
    public static func pathDirectories(_ path: String?, cwd: String?) -> [String] {
        let here = cwd.map { ($0 as NSString).standardizingPath }
        return (path ?? "").split(separator: ":", omittingEmptySubsequences: true).map(String.init).filter {
            $0.hasPrefix("/") && ($0 as NSString).standardizingPath != here
        }
    }

    /// The absolute path of the first trusted `codex`. An explicit choice
    /// (FREEFALL_CODEX_BIN) must be absolute and trusted, and nothing else
    /// is tried. `isTrusted` checks an absolute path (see `trustedExecutable`).
    public static func find(path: String?, home: String, explicit: String? = nil, nvmBins: [String] = [],
                            cwd: String? = FileManager.default.currentDirectoryPath,
                            isTrusted: (String) -> Bool) -> String? {
        if let explicit, !explicit.trimmingCharacters(in: .whitespaces).isEmpty {
            let p = (explicit as NSString).expandingTildeInPath
            return p.hasPrefix("/") && isTrusted(p) ? p : nil
        }
        var seen = Set<String>()
        for dir in candidateDirectories(home: home, nvmBins: nvmBins) + pathDirectories(path, cwd: cwd)
        where dir.hasPrefix("/") && seen.insert(dir).inserted {
            let candidate = (dir as NSString).appendingPathComponent("codex")
            if isTrusted(candidate) { return candidate }
        }
        return nil
    }

    /// Owned by root or this user, not writable by others, and group-writable
    /// only for wheel or admin (Homebrew's /opt/homebrew/bin is admin-writable).
    public static func safeOwner(uid: UInt32, gid: UInt32, mode: UInt16, me: UInt32) -> Bool {
        guard uid == 0 || uid == me, mode & 0o002 == 0 else { return false }
        return mode & 0o020 == 0 || gid == 0 || gid == 80
    }

    /// An absolute executable file that only root, admins or this user can
    /// replace: the file, its folder, and the file and folder a symlink points
    /// to. Same rule as `trusted_executable` in the brain.
    public static func trustedExecutable(_ path: String, fm: FileManager = .default, me: UInt32 = getuid()) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let real = (path as NSString).resolvingSymlinksInPath
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: real, isDirectory: &isDir), !isDir.boolValue, fm.isExecutableFile(atPath: real)
        else { return false }
        let checks = Set([(path as NSString).deletingLastPathComponent, real, (real as NSString).deletingLastPathComponent])
        return checks.allSatisfy { safeItem($0, fm: fm, me: me) }
    }

    /// `safeOwner` for an item on disk; false when it cannot be read.
    public static func safeItem(_ p: String, fm: FileManager = .default, me: UInt32 = getuid()) -> Bool {
        guard let a = try? fm.attributesOfItem(atPath: p),
              let uid = (a[.ownerAccountID] as? NSNumber)?.uint32Value,
              let gid = (a[.groupOwnerAccountID] as? NSNumber)?.uint32Value,
              let mode = (a[.posixPermissions] as? NSNumber)?.uint16Value else { return false }
        return safeOwner(uid: uid, gid: gid, mode: mode, me: me)
    }

    /// The environment `codex login status` gets: no keys, PATH of trusted folders only.
    public static func childEnvironment(_ env: [String: String], codex: String, home: String, nvmBins: [String] = [],
                                        isSafeFolder: (String) -> Bool = { safeItem($0) }) -> [String: String] {
        let keep: Set<String> = ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM", "CODEX_HOME",
                                 "SSL_CERT_FILE", "SSL_CERT_DIR", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY",
                                 "https_proxy", "http_proxy", "no_proxy", "all_proxy", "__CF_USER_TEXT_ENCODING"]
        var out = env.filter { keep.contains($0.key) || $0.key.hasPrefix("LC_") }
        var path: [String] = []
        let dirs = [(codex as NSString).deletingLastPathComponent,
                    ((codex as NSString).resolvingSymlinksInPath as NSString).deletingLastPathComponent]
            + candidateDirectories(home: home, nvmBins: nvmBins) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        for d in dirs where d.hasPrefix("/") && !path.contains(d) && isSafeFolder(d) { path.append(d) }
        out["PATH"] = path.joined(separator: ":")
        return out
    }

    /// `codex login status` -> a category. The text itself is never kept.
    public static func classify(exitCode: Int32, output: String) -> SignIn {
        let t = output.lowercased()
        if exitCode != 0 || t.contains("not logged in") { return .signedOut }
        if t.contains("chatgpt") { return .chatgpt }
        if t.contains("api key") { return .apiKey }
        return .unknown
    }
}
