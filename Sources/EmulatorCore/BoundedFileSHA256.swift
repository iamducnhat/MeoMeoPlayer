import CryptoKit
import Foundation

/// Hashes a file handle without retaining one autoreleased `Data` object per
/// chunk.  `FileHandle.read(upToCount:)` may bridge each returned chunk to an
/// autorelease pool; keeping the read and digest update inside a per-chunk
/// pool bounds the temporary storage while preserving the streamed SHA-256
/// result.
public enum BoundedFileSHA256 {
    public static let defaultChunkBytes = 1 * 1_024 * 1_024

    public enum Error: Swift.Error, Equatable {
        case invalidChunkSize(Int)
    }

    /// Reads and hashes the current file position. The handle remains owned by
    /// the caller and is neither closed nor rewound.
    public static func digest(
        from handle: FileHandle,
        chunkBytes: Int = defaultChunkBytes
    ) throws -> SHA256.Digest {
        guard chunkBytes > 0 else {
            throw Error.invalidChunkSize(chunkBytes)
        }

        var digest = SHA256()
        while true {
            var reachedEnd = false
            var readError: Swift.Error?
            autoreleasepool {
                do {
                    let chunk = try handle.read(upToCount: chunkBytes) ?? Data()
                    if chunk.isEmpty {
                        reachedEnd = true
                    } else {
                        digest.update(data: chunk)
                    }
                } catch {
                    readError = error
                }
            }
            if let readError {
                throw readError
            }
            if reachedEnd {
                return digest.finalize()
            }
        }
    }

    public static func hexDigest(
        from handle: FileHandle,
        chunkBytes: Int = defaultChunkBytes
    ) throws -> String {
        try digest(from: handle, chunkBytes: chunkBytes)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
