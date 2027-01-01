import Foundation

extension CleanupAnalyzer {
    /// Files in chat apps are suggested one by one, and only from this size.
    static let largeChatFile: Int64 = 50_000_000

    private static let chatApps: Set<String> = [
        "com.whatsapp", "com.whatsapp.w4b", "com.viber.voip", "jp.naver.line.android", "com.tencent.mm", "com.kakao.talk",
        "com.discord", "com.facebook.orca", "ch.threema.app", "com.skype.raider", "com.imo.android.imoim",
    ]
    private static let mediaFolders = ["Pictures", "Movies", "Music", "DCIM", "Download", "Podcasts", "Audiobooks", "Recordings"]
    static let installerTypes: Set<String> = ["apk", "apks", "apkm", "xapk"]

    private enum Chat { case telegram, other }

    /// The suggestions for a phone's shared storage, whose scan has `root` at its top.
    public static func analyzePhone(root: FileNode, index: ScanIndex, options o: Options, now: Date = Date()) -> [CleanupSuggestion] {
        let top = root.path
        func kids(_ p: String) -> [FileNode] { root.descendant(atPath: top + "/" + p)?.children ?? [] }
        var list = Collector(excluded: o.excluded)

        // Android creates these folders again when an app asks for them.
        var caches: [FileNode] = [], telegramCaches: [FileNode] = []
        for app in kids("Android/data") {
            let found = app.children.filter { $0.isDirectory && $0.size > 0 && ["cache", ".cache"].contains($0.name.lowercased()) }
            if isTelegram(app.name) { telegramCaches += found } else { caches += found }
        }
        list.add("phonecaches", "App caches", "Files apps keep in shared storage to speed things up. Apps recreate them when needed.",
                 "clock.arrow.circlepath", .safe, caches)

        list.add("phonethumbnails", "Thumbnails", "Small previews of your photos, videos and music. Android makes them again when needed.",
                 "photo.stack", .safe,
                 mediaFolders.flatMap { kids($0).filter { $0.name == ".thumbnails" && $0.size > 0 } })

        list.add("phonetrash", "Already in the phone's trash", "Files you deleted on the phone that it still keeps for a while. After this they can't be restored.",
                 "trash", .safe,
                 index.items.filter { $0.category == .trash && $0.name != ".nomedia" && $0.logicalSize > 0 })

        // Modified dates only: phones don't record when a file was opened.
        let cutoff = now.addingTimeInterval(-Double(o.downloadsDays) * 86_400)
        list.add("phonedownloads", "Old downloads", "Items in Download that haven't changed in \(o.downloadsDays) days. Phones don't record when a file was last opened, so you may still be using some.",
                 "arrow.down.circle", .review, kids("Download").filter { $0.name != ".thumbnails" && newest($0) < cutoff })

        list.add("phoneinstallers", "App installers", "APK files. Installed apps don't need them, but an app from outside the Play Store may be hard to download again.",
                 "shippingbox", .review,
                 index.items.filter { installerTypes.contains($0.ext) && $0.category != .trash && !$0.path.hasPrefix(top + "/Android/") })

        var telegram = telegramCaches, chats: [FileNode] = []
        for f in index.items where f.size >= largeChatFile && f.category != .trash {
            switch chat(Array(f.path.dropFirst(top.count).split(separator: "/").map(String.init).dropLast()), ext: f.ext) {
            case .telegram: telegram.append(f)
            case .other: chats.append(f)
            case nil: break
            }
        }
        list.add("phonetelegram", "Telegram files", "Telegram's cache, and its files over 50 MB. Telegram can usually download them again, but not those from secret chats or deleted messages.",
                 "paperplane", .review, telegram,
                 tip: "Telegram can also clear these itself, in its storage settings.")
        list.add("phonechats", "Large files in other chat apps", "Videos, photos and documents over 50 MB from apps such as WhatsApp. They usually can't be downloaded again. Chat backups are never listed.",
                 "bubble.left.and.bubble.right", .careful, chats)

        return list.sorted
    }

    private static func isTelegram(_ package: String) -> Bool { package.lowercased().contains("telegram") }

    /// The chat app that keeps a file in these folders, unless the file could be a chat backup or database.
    private static func chat(_ folders: [String], ext: String) -> Chat? {
        guard let first = folders.first else { return nil }
        var app = first
        if first == "Android" {
            guard folders.count > 2, ["data", "media"].contains(folders[1]) else { return nil }
            app = folders[2]
        }
        // Both apps used folders at the top of the storage before Android 11.
        if first == "Android" ? isTelegram(app) : app == "Telegram" {
            return folders.contains("Telegram") ? .telegram : nil
        }
        guard first == "Android" ? chatApps.contains(app) : ["WhatsApp", "WhatsApp Business"].contains(app) else { return nil }
        if folders.contains(where: { ["databases", "backups", "backup"].contains($0.lowercased()) }) { return nil }
        let kinds: Set<FileCategory> = [.videos, .images, .audio, .documents, .archives]
        return kinds.contains(Categorizer.fileCategory(ext: ext, override: nil)) ? .other : nil
    }

    /// A folder's own date says nothing about files deeper inside it.
    private static func newest(_ node: FileNode) -> Date {
        var date = node.modified, stack = node.children
        while let n = stack.popLast() {
            date = max(date, n.modified)
            stack += n.children
        }
        return date
    }
}
