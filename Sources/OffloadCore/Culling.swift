import Foundation
import ImageIO

/// Skimming + star ratings. Read-only toward the card: previews come from the JPEG every camera embeds in its raw
/// files, ratings are kept in Application Support and, once a raw file is on the editing SSD, written next to it as
/// an XMP sidecar (DSC00001.xmp), which Lightroom Classic reads when it imports the folder.
/// Never writes to a photo file, so MD5 verification is unaffected.

/// One shot: a raw file and any JPEG/HEIF taken with it (same folder + file name stem).
public struct PhotoGroup: Identifiable, Hashable, Sendable {
    public let primary: CardFile          // raw if there is one, else the first other photo file
    public let members: [CardFile]
    public var id: String { primary.label }
    /// Rating key: path without extension + size, so a re-used card (same DSC numbers, new photos) doesn't inherit stars.
    public var key: String { "\(Culling.stem(primary.rel))|\(primary.size)" }
    public var name: String { (primary.rel as NSString).lastPathComponent }
    public var isRaw: Bool { Culling.rawExts.contains(primary.url.pathExtension.lowercased()) }
}

public enum Culling {
    public static let rawExts: Set<String> = ["arw", "srf", "sr2", "cr2", "cr3", "nef", "nrw", "raf", "orf", "rw2", "pef", "dng", "3fr", "iiq", "x3f"]
    public static let imageExts: Set<String> = rawExts.union(["jpg", "jpeg", "hif", "heif", "heic", "png", "tif", "tiff"])

    static func stem(_ rel: String) -> String { (rel as NSString).deletingPathExtension }

    /// Groups card photos by folder + stem, raw first. Order follows file names (camera numbering ≈ capture order).
    public static func groups(_ photos: [CardFile]) -> [PhotoGroup] {
        let images = photos.filter { imageExts.contains($0.url.pathExtension.lowercased()) }
        let byStem = Dictionary(grouping: images) { stem($0.rel) }
        return byStem.keys.sorted().map { k in
            let fs = byStem[k]!.sorted { a, b in
                let ra = rawExts.contains(a.url.pathExtension.lowercased()), rb = rawExts.contains(b.url.pathExtension.lowercased())
                return ra != rb ? ra : a.rel < b.rel
            }
            return PhotoGroup(primary: fs[0], members: fs)
        }
    }

    /// The embedded preview (≈15 ms for a Sony ARW: ImageIO returns the camera's JPEG, it doesn't develop the raw).
    /// Falls back to decoding the image itself only for files with no usable embedded preview.
    public static func preview(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,      // honour EXIF orientation (portrait shots)
            kCGImageSourceShouldCacheImmediately: true,            // decode here, on the background thread
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

/// Ratings for one card, saved as JSON in Application Support/Offload/ratings/<card>.json after every change.
public final class RatingStore: @unchecked Sendable {
    public let file: URL
    private let lock = NSLock()
    private var ratings: [String: Int]

    public static func defaultFolder() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Offload/ratings", isDirectory: true)
    }

    /// `cardID`: the volume UUID (the volume name if the card has none).
    public init(cardID: String, folder: URL = RatingStore.defaultFolder()) {
        let safe = cardID.map { $0.isLetter || $0.isNumber || $0 == "-" ? String($0) : "_" }.joined()
        file = folder.appendingPathComponent("\(safe).json")
        ratings = (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: file))) ?? [:]
    }

    public subscript(_ g: PhotoGroup) -> Int { lock.withLock { ratings[g.key] ?? 0 } }

    public func set(_ g: PhotoGroup, _ stars: Int) {
        let s = min(5, max(0, stars))
        let data: Data? = lock.withLock {
            ratings[g.key] = s == 0 ? nil : s
            return try? JSONEncoder().encode(ratings)
        }
        guard let data else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    public var all: [String: Int] { lock.withLock { ratings } }
}

/// Minimal XMP sidecars Lightroom reads on import. Only files Offload wrote (marked with x:xmptk="Offload") are ever
/// changed or removed; a sidecar from anything else (e.g. Lightroom's own) is left alone.
public enum Sidecar {
    public static let marker = #"x:xmptk="Offload""#

    public enum Outcome: Equatable, Sendable { case written, removed, unchanged, keptOther }

    public static func url(for photo: URL) -> URL { photo.deletingPathExtension().appendingPathExtension("xmp") }

    public static func xml(rating: Int) -> String {
        """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" \(marker)>
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="\(rating)"/>
         </rdf:RDF>
        </x:xmpmeta>

        """
    }

    /// Rating 0 removes Offload's sidecar (if any). Only call for raw files that are already on the SSD.
    public static func write(rating: Int, for photo: URL) throws -> Outcome {
        let u = url(for: photo)
        let existing = try? String(contentsOf: u, encoding: .utf8)
        if let existing, !existing.contains(marker) { return .keptOther }
        if rating == 0 {
            guard existing != nil else { return .unchanged }
            try FileManager.default.removeItem(at: u)
            return .removed
        }
        let new = xml(rating: rating)
        if existing == new { return .unchanged }
        try new.write(to: u, atomically: true, encoding: .utf8)
        return .written
    }
}
