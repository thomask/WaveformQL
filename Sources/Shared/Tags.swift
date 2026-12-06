import Foundation
import AudioToolbox
import ImageIO

struct Artwork {
    var data: Data
    var mime: String
}

/// Tags as Vorbis-comment style (KEY, value) pairs plus a front cover.
/// FLAC stores them natively; AIFF/WAV get them as an ID3v2.3 chunk (what rekordbox, Serato, Traktor and Picard read).
struct Tags {
    var fields: [(key: String, value: String)] = []
    var artwork: Artwork?
    var isEmpty: Bool { fields.isEmpty && artwork == nil }

    static func read(from url: URL) -> Tags {
        var tags = Tags()
        // alwaysMapped: pages load on demand. mappedIfSafe would read the whole file on network volumes.
        if let data = try? Data(contentsOf: url, options: .alwaysMapped) {
            if url.pathExtension.lowercased() == "flac" {
                tags = FLACMetadata.readTags(data)
            } else {                     // AIFF / WAV chunk, or MP3's tag at the start of the file
                tags = ID3.parse(ChunkFile.findID3(data) ?? data)
            }
        }
        if tags.fields.isEmpty || tags.artwork == nil { addAudioToolboxTags(url, to: &tags) }
        return tags
    }

    /// Fields grouped by canonical key, in first-seen order.
    func grouped() -> [(key: String, values: [String])] {
        var order: [String] = []
        var values: [String: [String]] = [:]
        for (k, v) in fields {
            let key = Self.canonical[k] ?? k
            if values[key] == nil { order.append(key) }
            values[key, default: []].append(v)
        }
        return order.map { ($0, values[$0]!) }
    }

    private static let canonical = ["DESCRIPTION": "COMMENT", "YEAR": "DATE", "KEY": "INITIALKEY", "ORGANIZATION": "LABEL",
                                    "TEMPO": "BPM", "PUBLISHER": "LABEL"]

    // Fallback for files with tags AudioToolbox understands but we don't parse ourselves (e.g. WAV LIST/INFO).
    private static let audioToolboxKeys = ["title": "TITLE", "artist": "ARTIST", "album": "ALBUM", "genre": "GENRE",
                                           "year": "DATE", "track number": "TRACKNUMBER", "composer": "COMPOSER",
                                           "lyricist": "LYRICIST", "comments": "COMMENT", "tempo": "BPM",
                                           "key signature": "INITIALKEY", "copyright": "COPYRIGHT", "ISRC": "ISRC",
                                           "subtitle": "SUBTITLE"]

    private static func addAudioToolboxTags(_ url: URL, to tags: inout Tags) {
        var fileID: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &fileID) == noErr, let fid = fileID else { return }
        defer { AudioFileClose(fid) }
        if tags.fields.isEmpty,
           let info = audioFileProperty(fid, kAudioFilePropertyInfoDictionary, Unmanaged<CFDictionary>?.none)?.takeRetainedValue() as? [String: Any] {
            tags.fields = audioToolboxKeys.compactMap { atKey, key in
                guard let v = (info[atKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
                return (key, v)
            }.sorted { $0.key < $1.key }
        }
        if tags.artwork == nil, let data = audioFileProperty(fid, kAudioFilePropertyAlbumArtwork, Unmanaged<CFData>?.none)?
            .takeRetainedValue() as Data?, !data.isEmpty {
            tags.artwork = Artwork(data: data, mime: sniffMime(data))
        }
    }
}

/// A fixed-size AudioToolbox file property, or `fallback` when the file doesn't have it.
func audioFileProperty<T>(_ fid: AudioFileID, _ id: AudioFilePropertyID, _ fallback: T) -> T {
    var value = fallback, size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutableBytes(of: &value) { AudioFileGetProperty(fid, id, &size, $0.baseAddress!) }
    return status == noErr ? value : fallback
}

/// `sourceBits` is `afinfo`'s "source bit depth" (negative = float). For FLAC/ALAC mFormatFlags holds a bit-depth
/// code, so the float flag only means float for PCM.
func isFloat(_ f: AudioStreamBasicDescription, sourceBits: Int32) -> Bool {
    sourceBits < 0 || (f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags & kAudioFormatFlagIsFloat != 0)
}

func sniffMime(_ d: Data) -> String {
    if d.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
    if d.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
    return "image/jpeg"
}

// MARK: - ID3v2

enum ID3 {
    /// Vorbis key → ID3 text frame. Everything else round-trips through TXXX (Picard does the same).
    static let frameIDs = ["TITLE": "TIT2", "ARTIST": "TPE1", "ALBUM": "TALB", "ALBUMARTIST": "TPE2", "GENRE": "TCON",
                           "TRACKNUMBER": "TRCK", "DISCNUMBER": "TPOS", "COMPOSER": "TCOM", "BPM": "TBPM",
                           "INITIALKEY": "TKEY", "COPYRIGHT": "TCOP", "ISRC": "TSRC", "LABEL": "TPUB", "LYRICIST": "TEXT",
                           "SUBTITLE": "TIT3", "CONDUCTOR": "TPE3", "REMIXER": "TPE4", "ENCODEDBY": "TENC",
                           "MEDIA": "TMED", "GROUPING": "TIT1"]
    private static let keysByFrame = Dictionary(uniqueKeysWithValues: frameIDs.map { ($1, $0) })
        .merging(["TYER": "DATE", "TDRC": "DATE"]) { a, _ in a }
    /// ID3v2.2 (3-letter frames, written by iTunes into AIFFs) → v2.3, for the frames read here.
    private static let v22 = ["TT2": "TIT2", "TP1": "TPE1", "TAL": "TALB", "TP2": "TPE2", "TCO": "TCON", "TRK": "TRCK",
                              "TPA": "TPOS", "TCM": "TCOM", "TBP": "TBPM", "TKE": "TKEY", "TCR": "TCOP", "TRC": "TSRC",
                              "TPB": "TPUB", "TXT": "TEXT", "TT3": "TIT3", "TP3": "TPE3", "TP4": "TPE4", "TEN": "TENC",
                              "TMT": "TMED", "TT1": "TIT1", "TYE": "TYER", "TDA": "TDAT", "TXX": "TXXX", "COM": "COMM",
                              "PIC": "APIC"]

    static func parse(_ tag: Data) -> Tags {
        var tags = Tags()
        guard tag.count > 10, tag.starts(with: Array("ID3".utf8)), (2...4).contains(tag[3]) else { return tags }
        let version = tag[3], flags = tag[5]
        var d = tag.subdata(in: 10..<min(tag.count, 10 + tag.syncsafe(6)))
        if version < 4, flags & 0x80 != 0 { d = resynchronised(d) }   // v2.4 marks this per frame
        var pos = 0
        if version > 2, flags & 0x40 != 0, d.count >= 4 {               // skip the extended header
            pos = version == 4 ? d.syncsafe(0) : 4 + d.be32(0)
        }
        let headerSize = version == 2 ? 6 : 10
        var dayMonth: String?                                           // v2.3 TDAT, "DDMM"
        while pos + headerSize <= d.count, d[pos] != 0 {
            let id = version == 2 ? v22[d.ascii(pos, 3)] ?? "" : d.ascii(pos, 4)
            let size = version == 2 ? Int(d[pos + 3]) << 16 | Int(d[pos + 4]) << 8 | Int(d[pos + 5])
                : version == 4 ? d.syncsafe(pos + 4) : d.be32(pos + 4)
            let bodyStart = pos + headerSize
            guard size > 0, bodyStart + size <= d.count else { break }
            var body = d.subdata(in: bodyStart..<bodyStart + size)
            pos = bodyStart + size
            if version > 2 {
                let format = d[bodyStart - 1]
                // v2.3: compressed 0x80, encrypted 0x40, group byte 0x20. v2.4: group byte 0x40, compressed 0x08,
                // encrypted 0x04, unsynchronised 0x02, data length 0x01.
                if format & (version == 3 ? 0xC0 : 0x0C) != 0 { continue }
                let skip = (format & (version == 3 ? 0x20 : 0x40) != 0 ? 1 : 0) + (version == 4 && format & 0x01 != 0 ? 4 : 0)
                guard body.count > skip else { continue }
                body = body.subdata(in: skip..<body.count)
                if version == 4, format & 0x02 != 0 || flags & 0x80 != 0 { body = resynchronised(body) }
            }
            guard !body.isEmpty else { continue }
            let enc = body[0]
            let rest = body.subdata(in: 1..<body.count)

            switch id {
            case "TXXX":
                let (desc, value) = splitTerminated(rest, encoding: enc)
                let key = decode(desc, enc).uppercased()
                if !key.isEmpty { tags.fields.append((key, decode(value, enc))) }
            case "COMM":
                guard rest.count > 3 else { continue }
                let (_, text) = splitTerminated(rest.subdata(in: 3..<rest.count), encoding: enc)
                let s = decode(text, enc)
                if !s.isEmpty { tags.fields.append(("COMMENT", s)) }
            case "APIC":
                // v2.3/2.4: MIME type, zero-terminated. v2.2: 3-letter image format ("JPG").
                guard version > 2 || rest.count > 3 else { continue }
                let (mimeData, afterMime) = version == 2 ? (rest.subdata(in: 0..<3), rest.subdata(in: 3..<rest.count))
                    : splitTerminated(rest, encoding: 0)
                guard afterMime.count > 1 else { continue }
                let pictureType = afterMime[0]
                let (_, image) = splitTerminated(afterMime.subdata(in: 1..<afterMime.count), encoding: enc)
                if tags.artwork == nil || pictureType == 3 {
                    let mime = String(decoding: mimeData, as: UTF8.self)
                    tags.artwork = Artwork(data: image, mime: mime.contains("/") ? mime : sniffMime(image))
                }
            case "TDAT":
                dayMonth = decode(rest, enc)
            default:
                if let key = keysByFrame[id] {
                    let s = decode(rest, enc)
                    if !s.isEmpty { tags.fields.append((key, s)) }
                }
            }
        }
        // v2.3 keeps the year (TYER) and day + month (TDAT) apart.
        if let dm = dayMonth?.wholeMatch(of: #/(\d\d)(\d\d)/#),
           let i = tags.fields.firstIndex(where: { $0.key == "DATE" && $0.value.wholeMatch(of: #/\d{4}/#) != nil }) {
            tags.fields[i].value += "-\(dm.2)-\(dm.1)"
        }
        return tags
    }

    /// Undoes ID3 unsynchronisation: every FF 00 back to FF.
    private static func resynchronised(_ d: Data) -> Data {
        var out = Data(capacity: d.count)
        for (i, b) in d.enumerated() where !(b == 0 && i > 0 && d[i - 1] == 0xFF) { out.append(b) }
        return out
    }

    /// ID3v2.3, UTF-16 text (the most widely read flavour).
    static func build(_ tags: Tags) -> Data {
        var frames = Data()
        func frame(_ id: String, _ body: Data) {
            frames.append(Data(id.utf8))
            frames.appendBE32(body.count)
            frames.append(contentsOf: [0, 0])
            frames.append(body)
        }
        func utf16(_ s: String) -> Data { Data([0xFF, 0xFE]) + s.data(using: .utf16LittleEndian)! }

        for (key, values) in tags.grouped() {
            let value = values.joined(separator: "; ")
            switch key {
            case "COMMENT": frame("COMM", Data([1]) + Data("eng".utf8) + utf16("") + Data([0, 0]) + utf16(value))
            case "DATE":                                                    // v2.3 has no full-date frame
                frame("TYER", Data([1]) + utf16(String(value.prefix(4))))
                if let m = value.prefixMatch(of: #/\d{4}-(\d\d)-(\d\d)/#) { frame("TDAT", Data([1]) + utf16("\(m.2)\(m.1)")) }
            default:
                if let id = frameIDs[key] {
                    frame(id, Data([1]) + utf16(value))
                } else {
                    frame("TXXX", Data([1]) + utf16(key) + Data([0, 0]) + utf16(value))
                }
            }
        }
        if let art = tags.artwork {
            frame("APIC", Data([0]) + Data(art.mime.utf8) + Data([0, 3, 0]) + art.data)
        }
        let n = frames.count
        return Data("ID3".utf8) + Data([3, 0, 0,
                                        UInt8(n >> 21 & 0x7F), UInt8(n >> 14 & 0x7F), UInt8(n >> 7 & 0x7F), UInt8(n & 0x7F)]) + frames
    }

    private static func decode(_ bytes: Data, _ encoding: UInt8) -> String {
        let s: String?
        switch encoding {
        case 0: s = String(data: bytes, encoding: .isoLatin1)
        case 1: s = String(data: bytes, encoding: .utf16)
        case 2: s = String(data: bytes, encoding: .utf16BigEndian)
        default: s = String(data: bytes, encoding: .utf8)
        }
        return (s ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespaces))
            .replacingOccurrences(of: "\0", with: "; ")   // ID3v2.4 multi-value separator
    }

    /// Splits at the first string terminator (1 zero byte, or 2 aligned zero bytes for UTF-16).
    private static func splitTerminated(_ d: Data, encoding: UInt8) -> (Data, Data) {
        let wide = encoding == 1 || encoding == 2
        var i = 0
        while i < d.count {
            if wide {
                if i + 1 < d.count, d[i] == 0, d[i + 1] == 0 { return (d.subdata(in: 0..<i), d.subdata(in: i + 2..<d.count)) }
                i += 2
            } else {
                if d[i] == 0 { return (d.subdata(in: 0..<i), d.subdata(in: i + 1..<d.count)) }
                i += 1
            }
        }
        return (d, Data())
    }
}

// MARK: - AIFF / WAV chunks

enum ChunkFile {
    /// The "ID3 " (AIFF) or "id3 " (WAV) chunk, if any.
    static func findID3(_ d: Data) -> Data? {
        guard d.count >= 12 else { return nil }
        let riff = d.starts(with: Array("RIFF".utf8))
        guard riff || d.starts(with: Array("FORM".utf8)) else { return nil }
        var pos = 12
        while pos + 8 <= d.count {
            let size = riff ? d.le32(pos + 4) : d.be32(pos + 4)
            if d.ascii(pos, 4).lowercased() == "id3 " {
                return d.subdata(in: pos + 8..<min(d.count, pos + 8 + size))
            }
            pos += 8 + size + (size & 1)
        }
        return nil
    }

    /// Appends an ID3 chunk and fixes up the RIFF/FORM size.
    static func appendID3(_ id3: Data, to url: URL) throws {
        let h = try FileHandle(forUpdating: url)
        defer { try? h.close() }
        let header = try h.read(upToCount: 4) ?? Data()
        let riff = header == Data("RIFF".utf8)
        guard riff || header == Data("FORM".utf8) else { throw CocoaError(.fileReadCorruptFile) }
        var end = Int(try h.seekToEnd())
        if end % 2 == 1 {
            try h.write(contentsOf: Data([0]))
            end += 1
        }
        var chunk = Data((riff ? "id3 " : "ID3 ").utf8)
        if riff { chunk.appendLE32(id3.count) } else { chunk.appendBE32(id3.count) }
        chunk.append(id3)
        if id3.count % 2 == 1 { chunk.append(0) }
        try h.write(contentsOf: chunk)

        var size = Data()
        if riff { size.appendLE32(end + chunk.count - 8) } else { size.appendBE32(end + chunk.count - 8) }
        try h.seek(toOffset: 4)
        try h.write(contentsOf: size)
    }
}

// MARK: - FLAC metadata blocks

enum FLACMetadata {
    private static let padding: UInt8 = 1, vorbisComment: UInt8 = 4, picture: UInt8 = 6

    private static func blocks(_ d: Data) -> (blocks: [(type: UInt8, data: Data)], audioOffset: Int)? {
        guard d.count > 8, d.starts(with: Array("fLaC".utf8)) else { return nil }
        var pos = 4
        var result: [(UInt8, Data)] = []
        while pos + 4 <= d.count {
            let header = d[pos]
            let length = Int(d[pos + 1]) << 16 | Int(d[pos + 2]) << 8 | Int(d[pos + 3])
            guard pos + 4 + length <= d.count else { return nil }
            result.append((header & 0x7F, d.subdata(in: pos + 4..<pos + 4 + length)))
            pos += 4 + length
            if header & 0x80 != 0 { break }
        }
        return (result, pos)
    }

    static func readTags(_ d: Data) -> Tags {
        var tags = Tags()
        guard let parsed = blocks(d) else { return tags }
        for (type, b) in parsed.blocks {
            if type == vorbisComment, b.count >= 8 {
                var pos = 4 + b.le32(0)                  // skip vendor string
                guard pos + 4 <= b.count else { continue }
                let count = b.le32(pos)
                pos += 4
                for _ in 0..<count {
                    guard pos + 4 <= b.count else { break }
                    let len = b.le32(pos)
                    guard pos + 4 + len <= b.count else { break }
                    let entry = String(decoding: b.subdata(in: pos + 4..<pos + 4 + len), as: UTF8.self)
                    pos += 4 + len
                    if let eq = entry.firstIndex(of: "=") {
                        tags.fields.append((entry[..<eq].uppercased(), String(entry[entry.index(after: eq)...])))
                    }
                }
            } else if type == picture, b.count >= 32 {
                let pictureType = b.be32(0)
                let mimeLen = b.be32(4)
                guard 8 + mimeLen + 4 <= b.count else { continue }
                let mime = b.ascii(8, mimeLen)
                var pos = 8 + mimeLen
                pos += 4 + b.be32(pos) + 16                   // description, width/height/depth/colors
                guard pos + 4 <= b.count else { continue }
                let len = b.be32(pos)
                guard pos + 4 + len <= b.count else { continue }
                if tags.artwork == nil || pictureType == 3 {
                    tags.artwork = Artwork(data: b.subdata(in: pos + 4..<pos + 4 + len), mime: mime)
                }
            }
        }
        return tags
    }

    /// Replaces the file's Vorbis comment and picture blocks with `tags`, leaving audio frames untouched.
    static func write(_ tags: Tags, to url: URL) throws {
        let d = try Data(contentsOf: url)
        guard let parsed = blocks(d) else { throw CocoaError(.fileReadCorruptFile) }
        var out = parsed.blocks.filter { ![padding, vorbisComment, picture].contains($0.type) }

        var comment = Data()
        let vendor = Data("WaveformQL".utf8)
        comment.appendLE32(vendor.count)
        comment.append(vendor)
        comment.appendLE32(tags.fields.count)
        for (k, v) in tags.fields {
            let entry = Data("\(k)=\(v)".utf8)
            comment.appendLE32(entry.count)
            comment.append(entry)
        }
        out.append((vorbisComment, comment))

        if let art = tags.artwork, art.data.count < 0xFF_0000 {
            var p = Data()
            p.appendBE32(3)                                   // front cover
            p.appendBE32(art.mime.utf8.count)
            p.append(Data(art.mime.utf8))
            p.appendBE32(0)                                   // no description
            let (w, h) = imageSize(art.data)
            p.appendBE32(w); p.appendBE32(h); p.appendBE32(24); p.appendBE32(0)
            p.appendBE32(art.data.count)
            p.append(art.data)
            out.append((picture, p))
        }
        out.append((padding, Data(count: 8192)))              // room for taggers to edit in place

        var file = Data("fLaC".utf8)
        for (i, block) in out.enumerated() {
            let n = block.data.count
            file.append(contentsOf: [(i == out.count - 1 ? 0x80 : 0) | block.type, UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
            file.append(block.data)
        }
        file.append(d.subdata(in: parsed.audioOffset..<d.count))
        try file.write(to: url, options: .atomic)
    }

    private static func imageSize(_ data: Data) -> (Int, Int) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return (0, 0) }
        return (props[kCGImagePropertyPixelWidth] as? Int ?? 0, props[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }
}

// MARK: - Byte helpers (on zero-based Data)

extension Data {
    func be32(_ i: Int) -> Int { Int(self[i]) << 24 | Int(self[i + 1]) << 16 | Int(self[i + 2]) << 8 | Int(self[i + 3]) }
    func le32(_ i: Int) -> Int { Int(self[i]) | Int(self[i + 1]) << 8 | Int(self[i + 2]) << 16 | Int(self[i + 3]) << 24 }
    func syncsafe(_ i: Int) -> Int {
        Int(self[i] & 0x7F) << 21 | Int(self[i + 1] & 0x7F) << 14 | Int(self[i + 2] & 0x7F) << 7 | Int(self[i + 3] & 0x7F)
    }
    func ascii(_ i: Int, _ n: Int) -> String { String(decoding: self[i..<Swift.min(count, i + n)], as: UTF8.self) }
    mutating func appendBE32(_ v: Int) { append(contentsOf: [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }
    mutating func appendLE32(_ v: Int) { append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)]) }
}
