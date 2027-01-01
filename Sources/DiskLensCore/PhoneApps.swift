import Foundation

/// An app on a phone, with the sizes Android measured for it.
public struct PhoneApp: Identifiable, Hashable, Sendable {
    /// The package name, such as "com.whatsapp".
    public let id: String
    /// Worked out from the package name, because adb doesn't give the real one.
    public let name: String
    public let appSize: Int64
    /// Everything the app stored, including its cache and its folder in Android/data.
    public let dataSize: Int64
    public let cacheSize: Int64
    public let isSystem: Bool
    public let isDisabled: Bool
    /// False for apps installed since Android last measured, whose sizes are unknown.
    public var isMeasured = true

    public var total: Int64 { appSize + dataSize }
}

public enum PhoneApps {
    static let script = """
    echo '#installed'; pm list packages --user 0 2>/dev/null
    echo '#user'; pm list packages -3 --user 0 2>/dev/null
    echo '#disabled'; pm list packages -d --user 0 2>/dev/null
    echo '#sizes'; dumpsys diskstats 2>/dev/null
    echo '#end'
    """

    /// All apps, largest first. Blocks.
    public static func load(adb: ADB, serial: String) throws -> [PhoneApp] {
        guard let text = adb.run(["-s", serial, "shell", "-n", "-T", script], timeout: 30) else { throw PhoneError.interrupted }
        return try parse(text)
    }

    static func parse(_ text: String) throws -> [PhoneApp] {
        var section = "", installed = Set<String>(), user = Set<String>(), disabled = Set<String>(), lists: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#") { section = String(line); continue }
            switch section {
            case "#installed", "#user", "#disabled":
                guard line.hasPrefix("package:") else { continue }
                let id = line.dropFirst(8).trimmingCharacters(in: .whitespaces)
                switch section {
                case "#installed": installed.insert(id)
                case "#user": user.insert(id)
                default: disabled.insert(id)
                }
            case "#sizes":
                if let colon = line.range(of: ": [") { lists[String(line[..<colon.lowerBound])] = "[" + line[colon.upperBound...] }
            default: break
            }
        }
        guard section == "#end" else { throw PhoneError.interrupted }
        func list<T: Decodable>(_ key: String, _: T.Type) -> [T]? {
            lists[key].flatMap { try? JSONDecoder().decode([T].self, from: Data($0.utf8)) }
        }
        // The lists belong together by position, so they are only usable when complete.
        guard let ids = list("Package Names", String.self), let apps = list("App Sizes", Int64.self),
              let data = list("App Data Sizes", Int64.self), let caches = list("Cache Sizes", Int64.self),
              !ids.isEmpty, ids.count == apps.count, ids.count == data.count, ids.count == caches.count else {
            throw PhoneError.failed("This phone hasn't measured its apps yet. Android does that about once a day, usually while charging.")
        }
        var seen = Set<String>()
        let measured = ids.indices.compactMap { i -> PhoneApp? in
            // The report can still hold apps that were removed since.
            guard installed.contains(ids[i]), seen.insert(ids[i]).inserted else { return nil }
            return PhoneApp(id: ids[i], name: name(for: ids[i]), appSize: max(0, apps[i]), dataSize: max(0, data[i]), cacheSize: max(0, caches[i]),
                            isSystem: !user.contains(ids[i]), isDisabled: disabled.contains(ids[i]))
        }
        let others = user.subtracting(ids).map {
            PhoneApp(id: $0, name: name(for: $0), appSize: 0, dataSize: 0, cacheSize: 0, isSystem: false, isDisabled: disabled.contains($0), isMeasured: false)
        }
        return (measured + others).sorted { ($1.total, $0.id) < ($0.total, $1.id) }
    }

    // MARK: Uninstalling

    static func isValid(id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix(".") && id.utf8.allSatisfy { b in
            (97...122).contains(b | 32) || (48...57).contains(b) || b == UInt8(ascii: ".") || b == UInt8(ascii: "_")
        }
    }

    /// Uninstalls an app and everything it stored, for the phone's main user. Apps that came with the phone are refused. Blocks.
    public static func uninstall(_ id: String, adb: ADB, serial: String) throws {
        guard isValid(id: id) else { throw PhoneError.failed("This isn't a valid app.") }
        let script = "if pm list packages -3 --user 0 | grep -Fqx 'package:\(id)'; then pm uninstall --user 0 '\(id)' 2>&1; "
            + "else echo 'It is no longer installed, or came with the phone.'; fi; echo '#end'"
        // Large apps take a while to remove.
        guard let out = adb.run(["-s", serial, "shell", "-n", "-T", script], timeout: 120), out.contains("#end") else { throw PhoneError.interrupted }
        let lines = out.split(whereSeparator: \.isNewline).filter { $0 != "#end" }
        guard lines.contains("Success") else { throw PhoneError.failed(lines.last.map(String.init) ?? "The phone refused to uninstall this app.") }
    }

    // MARK: Names

    private static let known: [String: String] = [
        "com.whatsapp": "WhatsApp", "com.whatsapp.w4b": "WhatsApp Business", "org.telegram.messenger": "Telegram",
        "org.telegram.messenger.web": "Telegram", "com.instagram.android": "Instagram", "com.facebook.katana": "Facebook",
        "com.facebook.orca": "Messenger", "com.google.android.youtube": "YouTube", "com.google.android.apps.youtube.music": "YouTube Music",
        "com.google.android.gm": "Gmail", "com.google.android.apps.maps": "Google Maps", "com.google.android.apps.photos": "Google Photos",
        "com.google.android.apps.docs": "Google Drive", "com.google.android.googlequicksearchbox": "Google", "com.google.android.gms": "Google Play services",
        "com.android.vending": "Google Play Store", "com.android.chrome": "Chrome", "com.zhiliaoapp.musically": "TikTok",
        "com.ss.android.ugc.trill": "TikTok", "com.twitter.android": "X", "com.amazon.mp3": "Amazon Music", "com.amazon.avod.thirdpartyclient": "Prime Video",
        "com.amazon.kindle": "Kindle", "com.amazon.mShop.android.shopping": "Amazon Shopping", "com.netflix.mediaclient": "Netflix",
        "com.spotify.music": "Spotify", "com.snapchat.android": "Snapchat", "org.thoughtcrime.securesms": "Signal", "com.discord": "Discord",
        "com.microsoft.office.outlook": "Outlook", "com.microsoft.teams": "Microsoft Teams", "org.mozilla.firefox": "Firefox",
        "com.instagram.barcelona": "Threads", "com.adobe.lrmobile": "Adobe Lightroom", "com.adobe.reader": "Adobe Acrobat Reader",
        "com.lemon.lvoverseas": "CapCut", "com.paypal.android.p2pmobile": "PayPal", "com.amazon.dee.app": "Amazon Alexa",
        "de.number26.android": "N26", "de.bmw.connected.mobile20.row": "My BMW", "com.openai.chatgpt": "ChatGPT", "com.linkedin.android": "LinkedIn",
        "com.duckduckgo.mobile.android": "DuckDuckGo", "com.lgeha.nuts": "LG ThinQ", "com.sec.android.app.shealth": "Samsung Health",
        "com.samsung.android.oneconnect": "SmartThings", "com.samsung.android.spay": "Samsung Wallet", "com.google.android.inputmethod.latin": "Gboard",
        "com.google.ai.edge.gallery": "Google AI Edge Gallery", "com.booking": "Booking.com",
        "com.sec.android.app.sbrowser": "Samsung Internet", "com.sec.android.gallery3d": "Samsung Gallery",
    ]
    private static let generic: Set<String> = [
        "com", "org", "net", "de", "io", "co", "app", "apps", "android", "mobile", "client", "main", "google", "samsung", "sec", "release", "prod", "free", "pro", "lite",
    ]

    /// "com.example.photoEditor" becomes "Example Photo Editor". A guess, so the package name is always shown too.
    static func name(for id: String) -> String {
        if let n = known[id] { return n }
        let parts = id.split(separator: ".").map(String.init)
        let part = words(parts.last { !generic.contains($0.lowercased()) } ?? parts.last ?? id)
        // The last part alone can be as vague as "Reader", so the maker goes first.
        guard parts.count > 2 else { return part }
        let maker = parts[1] == "sec" ? "Samsung" : words(parts[1])
        return part.lowercased().hasPrefix(maker.lowercased()) || generic.contains(maker.lowercased()) && !["google", "samsung"].contains(maker.lowercased())
            ? part : maker + " " + part
    }

    /// The name of the app that an item in Android's app folders belongs to.
    public static func owner(ofPath path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let i = parts.firstIndex(of: "Android"), i + 2 < parts.count, ["data", "media", "obb", ".Trash"].contains(parts[i + 1]),
              parts[i + 2].contains(".") else { return nil }
        return name(for: parts[i + 2])
    }

    private static func words(_ part: String) -> String {
        var words = ""
        var previous: Character = " "
        for c in part.replacingOccurrences(of: "_", with: " ") {
            if c.isUppercase, previous.isLowercase { words += " " }
            words.append(previous == " " ? Character(c.uppercased().first.map(String.init) ?? " ") : c)
            previous = c
        }
        return words
    }
}
