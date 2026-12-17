import Foundation

/// High-level buckets that every byte on disk is assigned to.
public enum FileCategory: Int, CaseIterable, Codable, Sendable, Identifiable, Comparable {
    case videos, images, audio, documents, archives, apps, code, developer
    case caches, mail, iosBackups, appData, system, trash, other

    public var id: Int { rawValue }
    public static func < (a: FileCategory, b: FileCategory) -> Bool { a.rawValue < b.rawValue }

    public var title: String {
        switch self {
        case .videos: "Videos"
        case .images: "Images"
        case .audio: "Audio"
        case .documents: "Documents"
        case .archives: "Archives & Installers"
        case .apps: "Applications"
        case .code: "Source Code"
        case .developer: "Developer"
        case .caches: "Caches"
        case .mail: "Mail"
        case .iosBackups: "iOS Backups"
        case .appData: "App Data"
        case .system: "System"
        case .trash: "Trash"
        case .other: "Other"
        }
    }

    public var symbol: String {
        switch self {
        case .videos: "film"
        case .images: "photo"
        case .audio: "music.note"
        case .documents: "doc.text"
        case .archives: "archivebox"
        case .apps: "app.badge"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .developer: "hammer"
        case .caches: "clock.arrow.circlepath"
        case .mail: "envelope"
        case .iosBackups: "iphone"
        case .appData: "folder.badge.gearshape"
        case .system: "gearshape.2"
        case .trash: "trash"
        case .other: "questionmark.folder"
        }
    }

    /// sRGB hex used by the UI.
    public var colorHex: UInt32 {
        switch self {
        case .videos: 0xE5484D
        case .images: 0x30A46C
        case .audio: 0xF76B15
        case .documents: 0x0090FF
        case .archives: 0xAD7F58
        case .apps: 0x8E4EC6
        case .code: 0x12A594
        case .developer: 0x3E63DD
        case .caches: 0xE2A336
        case .mail: 0x00A2C7
        case .iosBackups: 0xD6409F
        case .appData: 0x7C66DC
        case .system: 0x8B8D98
        case .trash: 0x7A6A5A
        case .other: 0xB0B0B8
        }
    }
}

/// Assigns categories from file extensions and folder names.
public enum Categorizer {
    public static let ageBucketTitles = ["Under 30 days", "1–6 months", "6–12 months", "1–2 years", "Over 2 years"]

    static let extMap: [String: FileCategory] = {
        var m: [String: FileCategory] = [:]
        func add(_ c: FileCategory, _ list: String) {
            for e in list.split(separator: " ") { m[String(e)] = c }
        }
        add(.videos, "mp4 mov m4v mkv avi wmv flv webm mpg mpeg 3gp mts m2ts vob ogv braw r3d insv mxf divx hevc")
        add(.images, "jpg jpeg png gif heic heif tiff tif bmp webp raw cr2 cr3 nef arw dng orf rw2 raf srw psd svg ico icns avif jxl xcf sketch fig afphoto afdesign ai eps exr hdr tga")
        add(.audio, "mp3 m4a aac wav aiff aif flac ogg opus wma caf mid midi m4b m4p amr ape dsf aup3 m4r")
        add(.documents, "pdf doc docx xls xlsx ppt pptx pages numbers key txt rtf md markdown csv tsv epub mobi azw3 odt ods odp tex vcf ics eml msg one pub xps djvu")
        add(.archives, "zip rar 7z tar gz tgz bz2 xz zst lz4 lzma dmg pkg mpkg iso xip sparseimage img cab arj tbz txz")
        add(.code, "swift m mm h c cc cpp cxx hpp hh py js mjs cjs ts jsx tsx java kt kts go rs rb php cs fs html htm css scss sass less json yaml yml toml xml sh zsh bash fish sql ipynb vue svelte dart lua r scala pl pm ex exs erl hs clj elm zig nim gradle cmake mk proto graphql plist storyboard xib")
        add(.developer, "o a dylib so class jar war whl gem pyc pyo ipa apk aab wasm pch pcm swiftmodule swiftdoc swiftinterface tbd dsym hmap xcresult nupkg crate dex")
        return m
    }()

    /// Directory extensions that are treated as a single item ("package").
    public static let packageExtensions: [String: FileCategory] = [
        "app": .apps, "appex": .apps, "prefpane": .apps, "saver": .apps, "qlgenerator": .apps,
        "mdimporter": .apps, "plugin": .apps, "component": .audio, "vst": .audio, "vst3": .audio,
        "framework": .developer, "xcframework": .developer, "xcarchive": .developer, "dsym": .developer,
        "xcodeproj": .code, "xcworkspace": .code, "playground": .code, "xcresult": .developer,
        "photoslibrary": .images, "photolibrary": .images, "aplibrary": .images, "lrlibrary": .images,
        "musiclibrary": .audio, "logicx": .audio, "band": .audio,
        "tvlibrary": .videos, "imovielibrary": .videos, "fcpbundle": .videos, "theater": .videos, "rcproject": .videos,
        "sparsebundle": .archives, "pages": .documents, "numbers": .documents, "key": .documents, "rtfd": .documents,
        "kext": .system, "bundle": .other,
    ]

    /// Folders whose entire contents belong to the developer category.
    public static let developerDirNames: Set<String> = [
        "node_modules", ".venv", "venv", "__pycache__", "DerivedData", ".gradle", "Pods", ".build",
        ".next", ".nuxt", ".cargo", ".rustup", ".m2", ".npm", ".pnpm-store", ".yarn", ".tox",
        ".mypy_cache", ".pytest_cache", "CoreSimulator", ".terraform", ".cocoapods", ".android",
        ".conda", "miniconda3", "anaconda3", ".docker", ".bun", ".deno", ".nvm", ".pyenv", ".rbenv",
    ]

    /// Lower-cased extension of a file name, or "" when there is none or it looks bogus.
    public static func ext(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        let e = name[name.index(after: dot)...]
        guard !e.isEmpty, e.count <= 12 else { return "" }
        for ch in e.unicodeScalars where !(CharacterSet.alphanumerics.contains(ch) || ch == "_" || ch == "-") { return "" }
        return e.lowercased()
    }

    public static func category(forExtension ext: String) -> FileCategory {
        extMap[ext] ?? .other
    }

    /// Category for a file given the inherited folder override.
    public static func fileCategory(ext: String, override: FileCategory?) -> FileCategory {
        let byExt = category(forExtension: ext)
        guard let o = override else { return byExt }
        if o == .appData {
            switch byExt {
            case .videos, .images, .audio, .documents, .archives: return byExt
            default: return .appData
            }
        }
        return o
    }

    /// Category that a folder name imposes on everything below it.
    public static func directoryOverride(name: String, parentName: String, parentPath: String) -> FileCategory? {
        if parentPath == "/" {
            switch name {
            case "System", "usr", "bin", "sbin", "private", "cores", "Library", "etc", "var", "tmp": return .system
            case "opt": return .developer
            default: break
            }
        }
        if name == ".Trash" || name == ".Trashes" { return .trash }
        if parentName == "Library" {
            switch name {
            case "Caches": return .caches
            case "Mail": return .mail
            case "Developer": return .developer
            default: break
            }
        }
        if name == ".cache" { return .caches }
        if name == "Backup" && parentName == "MobileSync" { return .iosBackups }
        if developerDirNames.contains(name) { return .developer }
        if name == "Library" { return .appData }
        return nil
    }

    public static func ageBucket(_ date: Date, now: Date = Date()) -> Int {
        ageBucket(seconds: date.timeIntervalSince1970, now: now.timeIntervalSince1970)
    }

    public static func ageBucket(seconds t: TimeInterval, now: TimeInterval) -> Int {
        let days = (now - t) / 86_400
        if days < 30 { return 0 }
        if days < 182 { return 1 }
        if days < 365 { return 2 }
        if days < 730 { return 3 }
        return 4
    }
}
