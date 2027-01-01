import CryptoKit
import Foundation

/// Copies, renames and deletes files on a phone. All calls block.
public struct PhoneFiles: Sendable {
    public let adb: ADB
    public let storage: PhoneStorage
    public init(adb: ADB, storage: PhoneStorage) { self.adb = adb; self.storage = storage }

    public typealias Stop = @Sendable () -> Bool

    /// What happened to one item. `error` is nil when it worked completely.
    public struct Outcome: Sendable {
        public let path: String
        public var error: String?
        public init(path: String, error: String? = nil) { self.path = path; self.error = error }
    }

    // MARK: Rules

    private static let keptFolders: Set<String> = [
        "android", "android/data", "android/media", "android/obb", "alarms", "audiobooks", "dcim", "dcim/camera", "documents",
        "download", "movies", "music", "notifications", "pictures", "podcasts", "recordings", "ringtones",
    ]

    /// Folders that Android or its apps expect to exist, and anything outside the storage.
    public static func isProtected(_ path: String, in storage: PhoneStorage) -> Bool {
        guard path.hasPrefix(storage.path + "/") else { return true }
        let parts = path.dropFirst(storage.path.count).split(separator: "/", omittingEmptySubsequences: true)
        if parts.isEmpty || parts.contains(".") || parts.contains("..") { return true }
        return keptFolders.contains(parts.joined(separator: "/").lowercased())
    }

    /// Why a name can't be used, or nil if it can.
    public static func problem(withName name: String) -> String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty || name == "." || name == ".." { return "Enter a name." }
        if name.utf8.count > 255 { return "This name is too long." }
        if name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || "\"*/:<>?\\|".unicodeScalars.contains($0) }) {
            return "Names on a phone can't contain \" * / : < > ? \\ or |."
        }
        return nil
    }

    /// "photo.jpg" becomes "photo 2.jpg" and so on, until the name is free.
    static func freeName(_ name: String, isTaken: (String) throws -> Bool) rethrows -> String {
        guard try isTaken(name) else { return name }
        let ext = Categorizer.ext(of: name).isEmpty ? "" : "." + (name as NSString).pathExtension
        let base = name.dropLast(ext.count)
        var n = 2
        while try isTaken("\(base) \(n)\(ext)") { n += 1 }
        return "\(base) \(n)\(ext)"
    }

    // MARK: Simple changes

    public func rename(_ path: String, to name: String) throws {
        try check(path)
        if let p = Self.problem(withName: name) { throw PhoneError.failed(p) }
        let folder = (path as NSString).deletingLastPathComponent, old = (path as NSString).lastPathComponent
        let from = ADB.quote(path), to = ADB.quote(folder + "/" + name)
        // Phones ignore upper and lower case, so such a change goes through another name.
        let isSameName = old.lowercased() == name.lowercased()
        let temp = ADB.quote(folder + "/" + Self.tempName())
        try shell(isSameName
            ? "mv -n \(from) \(temp) && { mv -n \(temp) \(to) || { mv -n \(temp) \(from); false; }; }"
            : "if [ -e \(to) ]; then echo 'There is already an item with this name.'; false; else mv -n \(from) \(to) && [ ! -e \(from) ]; fi")
    }

    public func makeFolder(_ name: String, in folder: String) throws {
        if let p = Self.problem(withName: name) { throw PhoneError.failed(p) }
        try checkInside(folder)
        let path = ADB.quote(folder + "/" + name)
        try shell("if [ -e \(path) ]; then echo 'There is already an item with this name.'; false; else mkdir \(path); fi")
    }

    /// Deletes for good, but `emptyFolders` only if they are still empty. Items after a stop or a lost connection are reported as not deleted.
    public func delete(_ paths: [String], emptyFolders: Set<String> = [], isStopped: @escaping Stop = { false }, progress: (Int) -> Void = { _ in }) -> [Outcome] {
        var out: [Outcome] = []
        for path in paths {
            progress(out.count)
            if isStopped() { out.append(Outcome(path: path, error: "Stopped.")); continue }
            do {
                try check(path)
                let q = ADB.quote(path)
                try shell("if [ ! -e \(q) ]; then echo 'It is no longer there.'; false; else \(emptyFolders.contains(path) ? "rmdir" : "rm -rf") \(q) && [ ! -e \(q) ]; fi", isStopped: isStopped)
                out.append(Outcome(path: path))
            } catch { out.append(Outcome(path: path, error: error.localizedDescription)) }
        }
        return out
    }

    // MARK: Copying

    /// Copies a file or folder into a folder on the Mac, without replacing anything there.
    /// `started` gets the place where the copy grows.
    public func copyToMac(_ path: String, into folder: URL, isStopped: @escaping Stop = { false }, started: (URL) -> Void = { _ in }) throws -> URL {
        try checkInside(path)
        let fm = FileManager.default
        // Unfinished copies stay in a hidden folder that is removed again.
        let temp = folder.appendingPathComponent(Self.tempName())
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        let name = (path as NSString).lastPathComponent
        let part = temp.appendingPathComponent(name)
        started(part)
        try transfer(["pull", "-a", path, part.path], isStopped: isStopped)
        guard fm.fileExists(atPath: part.path) else { throw PhoneError.failed("The copy didn't arrive.") }
        let target = folder.appendingPathComponent(Self.freeName(name) { fm.fileExists(atPath: folder.appendingPathComponent($0).path) })
        try fm.moveItem(at: part, to: target) // fails if something took the name meanwhile
        return target
    }

    /// Copies a file or folder from the Mac into a folder on the phone, without replacing anything there.
    public func copyToPhone(_ file: URL, into folder: String, isStopped: @escaping Stop = { false }) throws {
        try checkInside(folder)
        let wanted = String(file.lastPathComponent.precomposedStringWithCanonicalMapping.map { "\"*:<>?\\|".contains($0) ? "_" : $0 })
        if let p = Self.problem(withName: wanted) { throw PhoneError.failed(p) }
        let temp = folder + "/" + Self.tempName()
        do {
            try transfer(["push", file.path, temp], isStopped: isStopped)
            let name = try Self.freeName(wanted) { try exists(folder + "/" + $0) }
            let to = ADB.quote(folder + "/" + name)
            try shell("[ ! -e \(to) ] && mv -n \(ADB.quote(temp)) \(to) && [ ! -e \(ADB.quote(temp)) ]")
        } catch {
            _ = try? shell("rm -rf \(ADB.quote(temp))")
            throw error
        }
    }

    /// Deletes from the phone only those files whose copy on the Mac has the same content.
    /// Files added or changed since the copy was made stay on the phone.
    public func deleteCopied(_ path: String, copy: URL, isStopped: @escaping Stop = { false }) throws -> Outcome {
        try check(path)
        var same: [String] = []
        var different = 0
        for (file, hash) in try hashes(below: path, isStopped: isStopped) {
            if isStopped() { throw PhoneError.failed("Stopped.") }
            let local = file == path ? copy : copy.appendingPathComponent(String(file.dropFirst(path.count + 1)))
            if Self.hash(of: local) == hash { same.append(file) } else { different += 1 }
        }
        // The originals are about to go, so the copies must really be on the disk.
        Self.flush(copy)
        for batch in Self.batches(same) {
            if isStopped() { throw PhoneError.failed("Stopped.") }
            try shell("rm -f " + batch.map(ADB.quote).joined(separator: " "))
        }
        let q = ADB.quote(path)
        // `rmdir` only removes empty folders, so nothing that wasn't compared can go.
        try shell("[ ! -d \(q) ] || find \(q) -depth -type d -exec rmdir {} \\; 2>/dev/null; true")
        if try exists(path) {
            return Outcome(path: path, error: different > 0 ? "\(different) file\(different == 1 ? "" : "s") didn't match the copy, so they were kept on the phone."
                                                            : "Some files weren't part of the copy, so they were kept on the phone.")
        }
        return Outcome(path: path)
    }

    // MARK: Helpers

    private static func tempName() -> String { ".DiskLens-copy-" + UUID().uuidString.prefix(8) }

    private func check(_ path: String) throws {
        if Self.isProtected(path, in: storage) { throw PhoneError.failed("This folder belongs to Android and can't be changed.") }
    }

    private func checkInside(_ path: String) throws {
        guard path == storage.path || path.hasPrefix(storage.path + "/"), !path.split(separator: "/").contains("..") else {
            throw PhoneError.failed("This isn't on the phone's storage.")
        }
    }

    private func exists(_ path: String) throws -> Bool {
        try shell("if [ -e \(ADB.quote(path)) ]; then echo yes; else echo no; fi") == "yes"
    }

    /// Runs commands on the phone. The last line of output confirms that they ran to the end.
    @discardableResult
    private func shell(_ script: String, isStopped: @escaping Stop = { false }) throws -> String {
        var data = Data()
        let (_, errors) = try adb.stream(["-s", storage.serial, "shell", "-n", "-T", "{ \(script)\n}; echo \"=$?\""], shouldStop: isStopped) { data.append($0) }
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        guard let last = lines.popLast(), last.hasPrefix("=") else {
            throw PhoneError.failed(isStopped() ? "Stopped." : "The connection to the phone was lost.")
        }
        let text = lines.joined(separator: "\n")
        guard last == "=0" else {
            let reason = (text.isEmpty ? errors : text).trimmingCharacters(in: .whitespacesAndNewlines)
            throw PhoneError.failed(reason.isEmpty ? "The phone refused this change." : reason)
        }
        return text
    }

    private func transfer(_ arguments: [String], isStopped: @escaping Stop) throws {
        var data = Data()
        let (status, errors) = try adb.stream(["-s", storage.serial] + arguments, shouldStop: isStopped) { data.append($0) }
        if isStopped() { throw PhoneError.failed("Stopped.") }
        guard status == 0 else {
            let lines = (errors + "\n" + String(decoding: data, as: UTF8.self)).split(whereSeparator: \.isNewline)
            throw PhoneError.failed(lines.last { $0.contains("error") || $0.contains("failed") }.map(String.init) ?? "The connection to the phone was lost.")
        }
    }

    /// SHA-256 of every file, worked out by the phone.
    func hashes(below path: String, isStopped: @escaping Stop = { false }) throws -> [(String, String)] {
        var data = Data()
        let (_, errors) = try adb.stream(["-s", storage.serial, "shell", "-n", "-T",
                                          "find \(ADB.quote(path)) -type f -print0 | xargs -0 -r sha256sum; echo END"], shouldStop: isStopped) { data.append($0) }
        if isStopped() { throw PhoneError.failed("Stopped.") }
        let text = String(decoding: data, as: UTF8.self)
        guard text.hasSuffix("END\n") else { throw PhoneError.interrupted }
        if errors.contains("too long") { throw PhoneError.failed("The phone couldn't compare all files.") }
        // Names with line breaks don't match here, so those files are kept.
        return text.split(separator: "\n").dropLast().compactMap { line in
            guard line.count > 66, line.dropFirst(64).hasPrefix("  ") else { return nil }
            let file = String(line.dropFirst(66))
            return file == path || file.hasPrefix(path + "/") ? (file, String(line.prefix(64))) : nil
        }
    }

    /// SHA-256 of the given files. Files that are gone or couldn't be read completely are left out.
    /// `progress` gets the number of files done. Stopping returns what is known so far.
    func hashes(of paths: [String], isStopped: @escaping Stop = { false }, progress: (Int) -> Void = { _ in }) throws -> [Data: String] {
        var out: [Data: String] = [:]
        var done = 0
        for batch in Self.batches(paths) {
            if isStopped() { break }
            var data = Data()
            let (_, errors) = try adb.stream(["-s", storage.serial, "shell", "-n", "-T",
                                              "sha256sum " + batch.map(ADB.quote).joined(separator: " ") + "; echo END"], shouldStop: isStopped) { chunk in
                data.append(chunk)
                progress(done + min(batch.count, data.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }))
            }
            done += batch.count
            if isStopped() { break }
            guard data.suffix(4) == Data("END\n".utf8) else { throw PhoneError.interrupted }
            let wanted = Set(batch.map { Data($0.utf8) })
            for line in data.split(separator: 10) where line.count > 66 && line.dropFirst(64).prefix(2) == Data("  ".utf8) {
                let path = Data(line.dropFirst(66)), hash = String(decoding: line.prefix(64), as: UTF8.self)
                // A hash of only part of a file could make different files look the same.
                if wanted.contains(path), !errors.contains(String(decoding: path, as: UTF8.self)), hash != Self.emptyHash { out[path] = hash }
            }
        }
        return out
    }

    private static let emptyHash = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()

    static func hash(of file: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        var sha = SHA256()
        do {
            while try autoreleasepool(invoking: { () throws -> Bool in
                guard let d = try h.read(upToCount: 4 << 20), !d.isEmpty else { return false }
                sha.update(data: d)
                return true
            }) {}
        } catch { return nil }
        fsync(h.fileDescriptor)
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func flush(_ url: URL) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_FULLFSYNC)
        close(fd)
    }

    /// Commands have a limited length.
    static func batches(_ paths: [String]) -> [[String]] {
        var out: [[String]] = [], size = 0
        for p in paths {
            let n = ADB.quote(p).utf8.count + 1
            if out.isEmpty || size + n > 3000 { out.append([]); size = 0 }
            out[out.count - 1].append(p)
            size += n
        }
        return out
    }
}
