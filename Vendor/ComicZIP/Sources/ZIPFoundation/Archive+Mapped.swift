import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension Archive {
    /// Only for immutable local archives. Reuse the already open file descriptor
    /// so a library rename cannot switch the underlying file between index and read.
    public func mappedStoredBytes(_ entry: Entry, limit: Int) -> Data? {
        #if canImport(Darwin) || canImport(Glibc)
        guard accessMode == .read, url.isFileURL, entry.type == .file, !entry.isCompressed,
              entry.uncompressedSize == entry.compressedSize, entry.uncompressedSize > 0,
              let length = Int(exactly: entry.uncompressedSize), length <= limit,
              let offset = Int(exactly: entry.dataOffset) else { return nil }
        let descriptor = fileno(archiveFile)
        var status = stat()
        guard descriptor >= 0, fstat(descriptor, &status) == 0,
              let size = Int(exactly: status.st_size), size >= length, offset <= size - length else { return nil }
        let skip = offset % Int(getpagesize())
        guard length <= Int.max - skip else { return nil }
        let bytes = skip + length
        guard let region = mmap(nil, bytes, PROT_READ, MAP_PRIVATE, descriptor, off_t(offset - skip)),
              region != MAP_FAILED else { return nil }
        return Data(bytesNoCopy: region.advanced(by: skip), count: length, deallocator: .custom { p, _ in
            munmap(p.advanced(by: -skip), bytes)
        })
        #else
        return nil
        #endif
    }
}
