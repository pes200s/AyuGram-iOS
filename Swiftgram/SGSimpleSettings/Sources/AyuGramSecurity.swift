import Foundation
import CryptoKit
import MachO
import Security

public enum AyuGramInstallSource: String {
    case sideload, enterprise, testflight, appstore, unknown
}

public enum AyuGramBuildStatus: String {
    case checking, official, modified, unknown
}

public struct AyuGramSigningInfo: Equatable {
    public var teamId: String
    public var teamName: String
    public var certificate: String
    public var profileName: String
    public var source: AyuGramInstallSource
    public var devices: Int

    public init(teamId: String, teamName: String, certificate: String, profileName: String, source: AyuGramInstallSource, devices: Int) {
        self.teamId = teamId
        self.teamName = teamName
        self.certificate = certificate
        self.profileName = profileName
        self.source = source
        self.devices = devices
    }

    /// A free Apple ID signs for a handful of own devices; anything else is a distributor.
    public func identifiesDistributor(status: AyuGramBuildStatus) -> Bool {
        return status == .modified || self.source != .sideload || self.devices > 3
    }
}

public struct AyuGramBlockRules: Equatable {
    public var teams: Set<String> = []
    public var builds: Set<Int> = []
    public var modified = false
    public var message: String?
    public var publishedBuild: Int?
    public var testers: Set<Int64> = []

    public init() {}

    public static func parse(_ data: Data) -> AyuGramBlockRules {
        var rules = AyuGramBlockRules()
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return rules
        }
        if let build = (object["build"] as? Int) ?? (object["build"] as? String).flatMap({ Int($0) }), build > 0 {
            rules.publishedBuild = build
        }
        guard let block = object["block"] as? [String: Any] else {
            return rules
        }
        if let testers = block["testers"] as? [Any] {
            rules.testers = Set(testers.compactMap { item -> Int64? in
                if let number = item as? Int64 {
                    return number
                }
                if let number = item as? Int {
                    return Int64(number)
                }
                if let text = item as? String {
                    return Int64(text.trimmingCharacters(in: .whitespaces))
                }
                return nil
            })
        }
        if let teams = block["teams"] as? [String] {
            rules.teams = Set(teams.map { $0.trimmingCharacters(in: .whitespaces).uppercased() }.filter { !$0.isEmpty })
        }
        if let builds = block["builds"] as? [Any] {
            rules.builds = Set(builds.compactMap { item -> Int? in
                if let number = item as? Int {
                    return number
                }
                if let text = item as? String {
                    return Int(text)
                }
                return nil
            })
        }
        rules.modified = (block["modified"] as? Bool) ?? false
        if let message = block["message"] as? String, !message.isEmpty {
            rules.message = String(message.prefix(1000))
        }
        return rules
    }

    public func matches(teamId: String, build: Int, status: AyuGramBuildStatus) -> Bool {
        if !teamId.isEmpty && self.teams.contains(teamId.uppercased()) {
            return true
        }
        if self.builds.contains(build) {
            return true
        }
        return self.modified && status == .modified
    }
}

public struct AyuGramReportTicket {
    public let rid: String
    public let token: String
}

private let ayuGramSeal: [UInt8] = []

public struct AyuGramOrigin: Equatable {
    public var repository: String
    public var build: Int
    public var variant: String
    public var commit: String
    public var run: String
    public var bundle: String
    public var platform: String = ""
    public var server: String = ""

    public static func open(_ sealed: [UInt8]) -> AyuGramOrigin? {
        guard sealed.count > 16 else {
            return nil
        }
        let nonce = Array(sealed[0 ..< 16])
        let salt = Array("ayugram-origin".utf8)
        var plain: [UInt8] = []
        plain.reserveCapacity(sealed.count - 16)
        var block: [UInt8] = []
        for (index, byte) in sealed[16...].enumerated() {
            if index % 32 == 0 {
                let counter = UInt32(index / 32)
                var input: [UInt8] = salt
                input.append(contentsOf: nonce)
                input.append(UInt8(truncatingIfNeeded: counter >> 24))
                input.append(UInt8(truncatingIfNeeded: counter >> 16))
                input.append(UInt8(truncatingIfNeeded: counter >> 8))
                input.append(UInt8(truncatingIfNeeded: counter))
                block = Array(SHA256.hash(data: input))
            }
            plain.append(byte ^ block[index % 32])
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(plain)) as? [String: Any], let build = object["b"] as? Int, build > 0 else {
            return nil
        }
        return AyuGramOrigin(
            repository: (object["r"] as? String) ?? "",
            build: build,
            variant: (object["v"] as? String) ?? "",
            commit: (object["c"] as? String) ?? "",
            run: (object["u"] as? String) ?? "",
            bundle: (object["i"] as? String) ?? "",
            platform: (object["p"] as? String) ?? "",
            server: (object["h"] as? String) ?? ""
        )
    }
}

public final class AyuGramSecurity {
    public static let shared = AyuGramSecurity()
    public static let didChange = Notification.Name("AyuGram.Security.didChange")
    public static let relayURL = "https://relay.mapixdev.com"
    public static let releaseURL = "https://github.com/mapix3/AyuGram-iOS/releases/download/build-"

    public static let officialRepository = "mapix3/AyuGram-iOS"

    public let signing: AyuGramSigningInfo
    public let origin: AyuGramOrigin?

    private let lock = NSLock()
    private var currentVariant = "standard"
    private let flagsKey = "ayugram.stats.flags"
    private let banReasonKey = "ayugram.moderation.reason"
    private let blockReasonKey = "ayugram.stats.note"
    private var currentStatus: AyuGramBuildStatus = .checking
    private var rules = AyuGramBlockRules()
    private var started = false
    private var watchdogArmed = false
    private let statsMarkerKey = "ayugram.stats.last"
    private let installIdKey = "ayugram.stats.id"
    private let accountsKey = "ayugram.stats.accounts"
    private let banKey = "ayugram.moderation.banned"
    private let banVerifiedKey = "ayugram.moderation.banverified"
    private let blockVerifiedKey = "ayugram.moderation.blockverified"
    private let modTsKey = "ayugram.moderation.ts"
    private let warningSeenKey = "ayugram.moderation.warning"
    private var lastModerationCheck: Date?
    private var currentWarning: String?

    private init() {
        self.signing = AyuGramSecurity.readSigning()
        self.origin = AyuGramOrigin.open(ayuGramSeal)
    }

    public var plistBuild: Int {
        return Int((Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "") ?? 0
    }

    public var build: Int {
        return self.origin?.build ?? self.plistBuild
    }

    public static func signature(_ value: String) -> String {
        guard !value.isEmpty else {
            return ""
        }
        let digest = SHA256.hash(data: Data("ayugram-sig|\(value)".utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    public static func copyKind(origin: AyuGramOrigin?, status: AyuGramBuildStatus, signing: AyuGramSigningInfo) -> String? {
        if origin?.repository != AyuGramSecurity.officialRepository {
            return "fork"
        }
        if status == .modified {
            return "modified"
        }
        let distributing: Set<AyuGramInstallSource> = [.enterprise, .testflight, .appstore]
        if distributing.contains(signing.source) || signing.devices > 3 {
            return "distributor"
        }
        return nil
    }

    public var isOfficialBundle: Bool {
        guard let expected = self.origin?.bundle, !expected.isEmpty else {
            return false
        }
        return AyuGramSecurity.signature(Bundle.main.bundleIdentifier ?? "") == expected
    }

    public var status: AyuGramBuildStatus {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.currentStatus
    }

    public var hasStarted: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.started
    }

    public static let tamperMessage = "You've deleted a critical security component from AyuGram. Re-build the IPA with this security component."

    /// Armed from the application core, independently of the security component itself. If that
    /// component was removed from a rebuilt IPA, `start` never runs and this fires `onTamper`.
    public func armTamperWatchdog(after seconds: Double, onTamper: @escaping () -> Void) {
        self.lock.lock()
        if self.watchdogArmed {
            self.lock.unlock()
            return
        }
        self.watchdogArmed = true
        self.lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: {
            if !self.hasStarted {
                DispatchQueue.main.async(execute: onTamper)
            }
        })
    }

    public var isBlocked: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.rules.matches(teamId: self.signing.teamId, build: self.build, status: self.currentStatus) || UserDefaults.standard.bool(forKey: self.banKey) || UserDefaults.standard.bool(forKey: self.flagsKey)
    }

    private let publishedBuildKey = "ayugram.release.published"
    private let testersKey = "ayugram.release.testers"

    public var isPrereleaseLocked: Bool {
        let published = UserDefaults.standard.integer(forKey: self.publishedBuildKey)
        guard published > 0, self.build > published else {
            return false
        }
        let hashes = self.accountHashes
        if hashes.isEmpty {
            return false
        }
        var allowed: [Int64] = [1272887902, 8914323197]
        allowed.append(contentsOf: (UserDefaults.standard.array(forKey: self.testersKey) as? [NSNumber] ?? []).map { $0.int64Value })
        return !allowed.contains(where: { hashes.contains(AyuGramSecurity.accountHash($0)) })
    }

    public var isBanned: Bool {
        return UserDefaults.standard.bool(forKey: self.banKey)
    }

    public static let moderationPublicKey: [UInt8] = [65, 233, 236, 154, 181, 70, 184, 86, 220, 26, 24, 9, 43, 62, 1, 212, 18, 138, 78, 120, 115, 95, 11, 22, 31, 63, 184, 70, 121, 188, 94, 143]

    public static let reasonCodes: Set<String> = ["scam", "resale", "abuse", "testflight", "modified", "fork"]

    public static func reasonText(_ value: String?) -> String? {
        guard let value else {
            return nil
        }
        let cleaned = value.components(separatedBy: .whitespacesAndNewlines).filter({ !$0.isEmpty }).joined(separator: " ")
        guard !cleaned.isEmpty, cleaned != "other", cleaned != "custom" else {
            return nil
        }
        return String(cleaned.prefix(200))
    }

    public var banReason: String? {
        guard self.isBanned else {
            return nil
        }
        return AyuGramSecurity.reasonText(UserDefaults.standard.string(forKey: self.banReasonKey))
    }

    public var blockReason: String? {
        guard UserDefaults.standard.bool(forKey: self.flagsKey) else {
            return nil
        }
        return AyuGramSecurity.reasonText(UserDefaults.standard.string(forKey: self.blockReasonKey))
    }

    public var pendingWarning: String? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.currentWarning
    }

    public static func accountHash(_ id: Int64) -> String {
        let digest = SHA256.hash(data: Data("ayugram-account|\(id)".utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    public var accountHashes: [String] {
        return UserDefaults.standard.stringArray(forKey: self.accountsKey) ?? []
    }

    public func noteAccount(_ id: Int64) {
        guard id != 0 else {
            return
        }
        let hash = AyuGramSecurity.accountHash(id)
        var hashes = self.accountHashes
        if hashes.contains(hash) {
            return
        }
        hashes.append(hash)
        UserDefaults.standard.set(Array(hashes.suffix(8)), forKey: self.accountsKey)
    }

    public func acknowledgeWarning() {
        self.lock.lock()
        let warning = self.currentWarning
        self.currentWarning = nil
        self.lock.unlock()
        if let warning {
            UserDefaults.standard.set(warning, forKey: self.warningSeenKey)
        }
    }

    private func checkPayload() -> [String: Any] {
        let status = self.status
        var body: [String: Any] = ["id": self.installId, "accounts": self.accountHashes]
        guard status != .checking else {
            return body
        }
        self.lock.lock()
        let variant = self.currentVariant
        self.lock.unlock()
        let bundle = Bundle.main.bundleIdentifier ?? ""
        body["check"] = true
        body["build"] = self.build
        body["variant"] = variant
        body["status"] = status.rawValue
        body["source"] = self.signing.source.rawValue
        body["devices"] = self.signing.devices
        body["tsig"] = AyuGramSecurity.signature(self.signing.teamId.uppercased())
        body["bsig"] = AyuGramSecurity.signature(bundle)
        body["official"] = self.isOfficialBundle
        body["repo"] = self.origin?.repository ?? ""
        if AyuGramSecurity.copyKind(origin: self.origin, status: status, signing: self.signing) != nil {
            let version = ProcessInfo.processInfo.operatingSystemVersion
            body["commit"] = self.origin?.commit ?? ""
            body["run"] = self.origin?.run ?? ""
            body["platform"] = self.origin?.platform ?? ""
            body["server"] = self.origin?.server ?? ""
            body["plistBuild"] = self.plistBuild
            body["team"] = self.signing.teamId
            body["teamName"] = AyuGramSecurity.signature(self.signing.teamName)
            body["cert"] = AyuGramSecurity.signature(self.signing.certificate)
            body["profile"] = self.signing.profileName
            body["bundle"] = bundle
            body["os"] = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            body["device"] = AyuGramSecurity.deviceModel
        }
        return body
    }

    private func moderationTrusted(object: [String: Any]) -> Bool {
        guard let ts = object["ts"] as? Int, let signatureText = object["sig"] as? String, let signature = Data(base64Encoded: signatureText) else {
            return false
        }
        let banned = (object["banned"] as? Bool) ?? false
        let blocked = (object["blocked"] as? Bool) ?? false
        let message = "ayugram-mod|\(self.installId)|\(banned ? 1 : 0)|\(blocked ? 1 : 0)|\(ts)"
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: Data(AyuGramSecurity.moderationPublicKey)), key.isValidSignature(signature, for: Data(message.utf8)) else {
            return false
        }
        guard ts > UserDefaults.standard.integer(forKey: self.modTsKey) else {
            return false
        }
        UserDefaults.standard.set(ts, forKey: self.modTsKey)
        return true
    }

    public func refreshModeration(force: Bool = false) {
        self.lock.lock()
        if !force, let last = self.lastModerationCheck, Date().timeIntervalSince(last) < 600.0 {
            self.lock.unlock()
            return
        }
        self.lastModerationCheck = Date()
        self.lock.unlock()
        guard let url = URL(string: AyuGramSecurity.relayURL + "/stats/status"), let body = try? JSONSerialization.data(withJSONObject: self.checkPayload()) else {
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20.0)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request, completionHandler: { data, response, error in
            session.finishTasksAndInvalidate()
            guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }
            let trusted = self.moderationTrusted(object: object)
            let banned = (object["banned"] as? Bool) ?? false
            var changed = false
            if banned {
                if !UserDefaults.standard.bool(forKey: self.banKey) {
                    changed = true
                }
                UserDefaults.standard.set(true, forKey: self.banKey)
                if trusted {
                    UserDefaults.standard.set(true, forKey: self.banVerifiedKey)
                }
            } else if trusted || !UserDefaults.standard.bool(forKey: self.banVerifiedKey) {
                if UserDefaults.standard.bool(forKey: self.banKey) {
                    changed = true
                }
                UserDefaults.standard.set(false, forKey: self.banKey)
                UserDefaults.standard.set(false, forKey: self.banVerifiedKey)
            }
            if let blocked = object["blocked"] as? Bool {
                if blocked {
                    if UserDefaults.standard.bool(forKey: self.flagsKey) != blocked {
                        changed = true
                    }
                    UserDefaults.standard.set(true, forKey: self.flagsKey)
                    if trusted {
                        UserDefaults.standard.set(true, forKey: self.blockVerifiedKey)
                    }
                } else if trusted || !UserDefaults.standard.bool(forKey: self.blockVerifiedKey) {
                    if UserDefaults.standard.bool(forKey: self.flagsKey) {
                        changed = true
                    }
                    UserDefaults.standard.set(false, forKey: self.flagsKey)
                    UserDefaults.standard.set(false, forKey: self.blockVerifiedKey)
                }
            }
            for (field, key) in [("banReason", self.banReasonKey), ("blockReason", self.blockReasonKey)] {
                let reason = object[field] as? String
                if UserDefaults.standard.string(forKey: key) != reason {
                    changed = true
                    UserDefaults.standard.set(reason, forKey: key)
                }
            }
            if let warning = object["warning"] as? String, !warning.isEmpty, warning != UserDefaults.standard.string(forKey: self.warningSeenKey) {
                self.lock.lock()
                if self.currentWarning != warning {
                    self.currentWarning = warning
                    changed = true
                }
                self.lock.unlock()
            }
            if changed {
                self.notify()
            }
        }).resume()
    }

    public var blockMessage: String? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.rules.message
    }

    public var installId: String {
        if let value = UserDefaults.standard.string(forKey: self.installIdKey), !value.isEmpty {
            return value
        }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: self.installIdKey)
        return value
    }

    public func applyManifest(_ data: Data) {
        let parsed = AyuGramBlockRules.parse(data)
        let wasLocked = self.isPrereleaseLocked
        if let published = parsed.publishedBuild {
            UserDefaults.standard.set(published, forKey: self.publishedBuildKey)
        }
        UserDefaults.standard.set(parsed.testers.sorted().map { NSNumber(value: $0) }, forKey: self.testersKey)
        let lockChanged = wasLocked != self.isPrereleaseLocked
        self.lock.lock()
        let changed = parsed != self.rules
        self.rules = parsed
        self.lock.unlock()
        if changed || lockChanged {
            self.notify()
        }
    }

    public func start(variant: String, statsEnabled: @escaping () -> Bool) {
        self.lock.lock()
        if self.started {
            self.lock.unlock()
            return
        }
        self.started = true
        self.currentVariant = variant
        self.lock.unlock()
        let variants = variant == "custom" ? ["custom", "standard"] : ["standard", "custom"]
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0, execute: {
            let local = AyuGramSecurity.localFingerprint()
            self.verify(local: local, variants: variants, completion: { status in
                self.setStatus(status)
            })
        })
    }

    public func sendStats(variant: String) {
        let day = Int(Date().timeIntervalSince1970 / 86400.0)
        let marker = "\(self.build)|\(day)|\(self.status.rawValue)|\(self.accountHashes.joined(separator: ","))"
        if UserDefaults.standard.string(forKey: self.statsMarkerKey) == marker {
            return
        }
        self.post(path: "/stats/ping", body: self.payload(variant: variant), completion: { ok in
            if ok {
                UserDefaults.standard.set(marker, forKey: self.statsMarkerKey)
            }
        })
    }

    public func report(text: String, target: Int64, targetName: String, attachments: Int, variant: String, completion: @escaping (Bool, AyuGramReportTicket?) -> Void) {
        var body = self.payload(variant: variant)
        body["text"] = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
        if target != 0 {
            body["target"] = String(target)
        }
        if !targetName.isEmpty {
            body["targetName"] = String(targetName.prefix(160))
        }
        body["attachments"] = attachments
        guard let url = URL(string: AyuGramSecurity.relayURL + "/stats/report"), let data = try? JSONSerialization.data(withJSONObject: body) else {
            completion(false, nil)
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20.0)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request, completionHandler: { data, response, error in
            session.finishTasksAndInvalidate()
            let ok = error == nil && (response as? HTTPURLResponse)?.statusCode == 200
            var ticket: AyuGramReportTicket?
            if ok, let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let rid = object["rid"] as? String, let token = object["token"] as? String {
                ticket = AyuGramReportTicket(rid: rid, token: token)
            }
            DispatchQueue.main.async {
                completion(ok, ticket)
            }
        }).resume()
    }

    public func attach(ticket: AyuGramReportTicket, data: Data, contentType: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: AyuGramSecurity.relayURL + "/stats/attach/" + ticket.rid) else {
            completion(false)
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120.0)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(ticket.token, forHTTPHeaderField: "X-AyuGram-Token")
        let session = URLSession(configuration: .ephemeral)
        session.uploadTask(with: request, from: data, completionHandler: { _, response, error in
            session.finishTasksAndInvalidate()
            let ok = error == nil && (response as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async {
                completion(ok)
            }
        }).resume()
    }

    private func setStatus(_ status: AyuGramBuildStatus) {
        self.lock.lock()
        let changed = self.currentStatus != status
        self.currentStatus = status
        self.lock.unlock()
        if changed {
            self.notify()
        }
    }

    private func notify() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: AyuGramSecurity.didChange, object: nil)
        }
    }

    private func payload(variant: String) -> [String: Any] {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let reveal = self.signing.identifiesDistributor(status: self.status)
        return [
            "id": self.installId,
            "build": self.build,
            "variant": variant,
            "source": self.signing.source.rawValue,
            "status": self.status.rawValue,
            "team": reveal ? self.signing.teamId : "",
            "teamName": reveal ? AyuGramSecurity.signature(self.signing.teamName) : "",
            "cert": reveal ? AyuGramSecurity.signature(self.signing.certificate) : "",
            "profile": reveal ? self.signing.profileName : "",
            "bundle": reveal ? (Bundle.main.bundleIdentifier ?? "") : "",
            "devices": self.signing.devices,
            "accounts": self.accountHashes,
            "os": "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            "device": AyuGramSecurity.deviceModel
        ]
    }

    private func post(path: String, body: [String: Any], completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: AyuGramSecurity.relayURL + path), let data = try? JSONSerialization.data(withJSONObject: body) else {
            completion(false)
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20.0)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request, completionHandler: { _, response, error in
            session.finishTasksAndInvalidate()
            completion(error == nil && (response as? HTTPURLResponse)?.statusCode == 200)
        }).resume()
    }

    private func verify(local: [String: String], variants: [String], completion: @escaping (AyuGramBuildStatus) -> Void) {
        guard let variant = variants.first else {
            completion(.modified)
            return
        }
        let build = self.build
        if let origin = self.origin, origin.build != self.plistBuild {
            completion(.modified)
            return
        }
        guard build > 0, let url = URL(string: "\(AyuGramSecurity.releaseURL)\(build)/AyuGram-\(variant)-\(build).integrity.json") else {
            completion(.modified)
            return
        }
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20.0), completionHandler: { data, response, error in
            session.finishTasksAndInvalidate()
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if error != nil || (code != 200 && code != 404) {
                completion(.unknown)
                return
            }
            if code == 200, let data, data.count < 262144, let remote = AyuGramSecurity.parseFingerprint(data, build: build), AyuGramSecurity.compare(local: local, remote: remote) == .official {
                completion(.official)
                return
            }
            self.verify(local: local, variants: Array(variants.dropFirst()), completion: completion)
        }).resume()
    }

    public static func parseFingerprint(_ data: Data, build: Int) -> [String: String]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let images = object["images"] as? [String: String] else {
            return nil
        }
        guard ((object["build"] as? Int) ?? 0) == build else {
            return nil
        }
        return images
    }

    public static func compare(local: [String: String], remote: [String: String]) -> AyuGramBuildStatus {
        if local.isEmpty || remote.isEmpty {
            return .modified
        }
        let executable = (Bundle.main.infoDictionary?["CFBundleExecutable"] as? String) ?? ""
        if !executable.isEmpty {
            guard let localExecutable = local[executable], let remoteExecutable = remote[executable], localExecutable == remoteExecutable else {
                return .modified
            }
        }
        for (image, hash) in local {
            guard let expected = remote[image], expected == hash else {
                return .modified
            }
        }
        return .official
    }

    public static func isFingerprintedImage(_ relative: String, executable: String) -> Bool {
        if relative == executable {
            return true
        }
        if relative.hasPrefix("PlugIns/") || relative.hasPrefix("Extensions/") {
            return false
        }
        if relative.hasSuffix(".dylib") {
            return true
        }
        let parts = relative.split(separator: "/").map(String.init)
        if parts.count == 3 && parts[0] == "Frameworks" && parts[1].hasSuffix(".framework") {
            return parts[2] + ".framework" == parts[1]
        }
        return false
    }

    public static func localFingerprint() -> [String: String] {
        var result: [String: String] = [:]
        let bundleName = (Bundle.main.bundlePath as NSString).lastPathComponent
        let marker = "/" + bundleName + "/"
        let executable = (Bundle.main.infoDictionary?["CFBundleExecutable"] as? String) ?? ""
        for index in 0 ..< _dyld_image_count() {
            guard let name = _dyld_get_image_name(index), let header = _dyld_get_image_header(index) else {
                continue
            }
            let path = String(cString: name)
            guard let range = path.range(of: marker) else {
                continue
            }
            let relative = String(path[range.upperBound...])
            guard AyuGramSecurity.isFingerprintedImage(relative, executable: executable) else {
                continue
            }
            var size: UInt = 0
            let section = header.withMemoryRebound(to: mach_header_64.self, capacity: 1, { pointer in
                return getsectiondata(pointer, "__TEXT", "__text", &size)
            })
            guard let section, size > 0 else {
                continue
            }
            let digest = SHA256.hash(data: UnsafeRawBufferPointer(start: UnsafeRawPointer(section), count: Int(size)))
            result[relative] = digest.map { String(format: "%02x", $0) }.joined()
        }
        return result
    }

    static var deviceModel: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine, { buffer in
            return String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
        })
    }

    static func provisioningPlist(_ data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound ..< data.endIndex) else {
            return nil
        }
        let slice = data.subdata(in: start.lowerBound ..< end.upperBound)
        return (try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil)) as? [String: Any]
    }

    static func keychainTeamId() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "ayugram.team.probe",
            kSecAttrService as String: "ayugram.team.probe",
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            var add = query
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, &result)
        }
        guard status == errSecSuccess, let attributes = result as? [String: Any], let group = attributes[kSecAttrAccessGroup as String] as? String, let prefix = group.split(separator: ".").first else {
            return nil
        }
        let value = String(prefix)
        return value.count == 10 ? value : nil
    }

    static func readSigning() -> AyuGramSigningInfo {
        var info = AyuGramSigningInfo(teamId: AyuGramSecurity.keychainTeamId() ?? "", teamName: "", certificate: "", profileName: "", source: .unknown, devices: 0)
        if let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"), let data = FileManager.default.contents(atPath: path), let plist = AyuGramSecurity.provisioningPlist(data) {
            if info.teamId.isEmpty, let teams = plist["TeamIdentifier"] as? [String], let first = teams.first {
                info.teamId = first
            }
            info.teamName = (plist["TeamName"] as? String) ?? ""
            info.profileName = (plist["Name"] as? String) ?? ""
            if let certificates = plist["DeveloperCertificates"] as? [Data], let first = certificates.first, let certificate = SecCertificateCreateWithData(nil, first as CFData) {
                info.certificate = (SecCertificateCopySubjectSummary(certificate) as String?) ?? ""
            }
            info.devices = (plist["ProvisionedDevices"] as? [String])?.count ?? 0
            info.source = (plist["ProvisionsAllDevices"] as? Bool) == true ? .enterprise : .sideload
        } else if let receipt = Bundle.main.value(forKey: "appStoreReceiptURL") as? URL {
            if receipt.lastPathComponent == "sandboxReceipt" {
                info.source = .testflight
            } else if FileManager.default.fileExists(atPath: receipt.path) {
                info.source = .appstore
            }
        }
        return info
    }
}

public extension AyuGramSecurity {
    static let allowsCommunicationNotifications: Bool = {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"), let data = FileManager.default.contents(atPath: path), let plist = AyuGramSecurity.provisioningPlist(data), let entitlements = plist["Entitlements"] as? [String: Any] else {
            return true
        }
        return (entitlements["com.apple.developer.usernotifications.communication"] as? Bool) == true
    }()
}
