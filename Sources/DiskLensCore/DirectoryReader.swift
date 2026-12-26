import Foundation
import Darwin

/// Lists a folder with `getattrlistbulk`, which returns names and sizes together.
/// Looking files up one by one is very slow on exFAT and on spinning disks.
enum DirectoryReader {
    private static let bufferSize = 128 * 1024

    /// Calls `body` for every entry except "." and "..", with nil when its details can't be read.
    /// `batch` runs now and then so long listings can report progress. Closes `fd`.
    static func read(fd: Int32, body: (String, stat?) -> Void, batch: () -> Void) {
        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        let common = UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_CRTIME)
            | UInt32(ATTR_CMN_MODTIME) | UInt32(ATTR_CMN_ACCTIME)
        let file = UInt32(ATTR_FILE_LINKCOUNT) | UInt32(ATTR_FILE_ALLOCSIZE) | UInt32(ATTR_FILE_DATALENGTH)
        attrs.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(bitPattern: ATTR_CMN_ERROR) | common
        attrs.fileattr = file

        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buf.deallocate() }
        var first = true
        while true {
            let count = getattrlistbulk(fd, &attrs, buf, bufferSize, 0)
            if count < 0 {
                if errno == EINTR { continue }
                // Not supported by this file system: list it the classic way.
                if first { readOneByOne(fd: fd, body: body, batch: batch) } else { close(fd) }
                return
            }
            if count == 0 { break }
            first = false
            var entry = UnsafeRawPointer(buf)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                parse(entry, fd: fd, common: common, file: file, body: body)
                entry += length
            }
            batch()
        }
        close(fd)
    }

    private static func parse(_ entry: UnsafeRawPointer, fd: Int32, common: UInt32, file: UInt32, body: (String, stat?) -> Void) {
        var p = entry + 4
        let returned = p.loadUnaligned(as: attribute_set_t.self)
        p += MemoryLayout<attribute_set_t>.size
        func next<T>(_: T.Type) -> T {
            defer { p += MemoryLayout<T>.size }
            return p.loadUnaligned(as: T.self)
        }
        // Fields are packed in bit order, except the error, which comes first.
        var failed = false
        if returned.commonattr & UInt32(bitPattern: ATTR_CMN_ERROR) != 0 { failed = next(UInt32.self) != 0 }
        guard returned.commonattr & UInt32(ATTR_CMN_NAME) != 0 else { return }
        let nameField = p
        let ref = next(attrreference_t.self)
        let cname = (nameField + Int(ref.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
        let name = String(cString: cname)

        // Only plain files are taken from the bulk data. Folders (mount points, firmlinks),
        // links and hard-linked files need a real lookup to be counted correctly.
        if !failed, returned.commonattr & common == common, returned.fileattr & file == file,
           next(fsobj_type_t.self) == VREG.rawValue {
            var st = stat()
            st.st_mode = S_IFREG
            st.st_birthtimespec = next(timespec.self)
            st.st_mtimespec = next(timespec.self)
            st.st_atimespec = next(timespec.self)
            let links = next(UInt32.self)
            st.st_blocks = blkcnt_t((next(off_t.self) + 511) / 512)
            st.st_size = next(off_t.self)
            if links <= 1 {
                st.st_nlink = 1
                body(name, st)
                return
            }
        }
        var st = stat()
        body(name, fstatat(fd, cname, &st, AT_SYMLINK_NOFOLLOW) == 0 ? st : nil)
    }

    /// One lookup per entry; works on every file system.
    static func readOneByOne(fd: Int32, body: (String, stat?) -> Void, batch: () -> Void) {
        guard let dir = fdopendir(fd) else { close(fd); return }
        defer { closedir(dir) }
        var n = 0
        while let ent = readdir(dir) {
            withUnsafePointer(to: &ent.pointee.d_name) { tuple in
                tuple.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cname in
                    if cname[0] == 46 && (cname[1] == 0 || (cname[1] == 46 && cname[2] == 0)) { return }
                    var st = stat()
                    body(String(cString: cname), fstatat(fd, cname, &st, AT_SYMLINK_NOFOLLOW) == 0 ? st : nil)
                }
            }
            n += 1
            if n % 100 == 0 { batch() }
        }
    }
}
