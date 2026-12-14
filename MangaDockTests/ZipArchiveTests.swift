import XCTest
@testable import MangaDock

/// 自写 ZIP 读取器。CBZ 能不能打开全靠它，格式细节（中央目录、垃圾条目过滤、
/// deflate）必须锁住。
final class ZipArchiveTests: XCTestCase {

    // MARK: - 造一个最小 ZIP

    private struct TestEntry {
        var name: String
        var method: UInt16
        var payload: Data          // 已压缩（stored 时即原文）
        var uncompressedSize: Int
    }

    private func appendU16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private func appendU32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    /// 按 ZIP 格式拼：本地头 + 数据区，然后中央目录，最后 EOCD。
    /// CRC 字段填 0 —— 读取器不校验 CRC。
    private func makeZip(_ entries: [TestEntry]) -> Data {
        var out = Data()
        var centrals: [(entry: TestEntry, offset: Int)] = []

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            centrals.append((entry, out.count))
            appendU32(0x04034b50, to: &out)          // local header signature
            appendU16(20, to: &out)                  // version needed
            appendU16(0, to: &out)                   // flags
            appendU16(entry.method, to: &out)
            appendU16(0, to: &out)                   // mod time
            appendU16(0, to: &out)                   // mod date
            appendU32(0, to: &out)                   // crc
            appendU32(UInt32(entry.payload.count), to: &out)
            appendU32(UInt32(entry.uncompressedSize), to: &out)
            appendU16(UInt16(nameData.count), to: &out)
            appendU16(0, to: &out)                   // extra length
            out.append(nameData)
            out.append(entry.payload)
        }

        let directoryOffset = out.count
        for (entry, offset) in centrals {
            let nameData = Data(entry.name.utf8)
            appendU32(0x02014b50, to: &out)          // central header signature
            appendU16(20, to: &out)                  // version made by
            appendU16(20, to: &out)                  // version needed
            appendU16(0, to: &out)                   // flags
            appendU16(entry.method, to: &out)
            appendU16(0, to: &out)
            appendU16(0, to: &out)
            appendU32(0, to: &out)                   // crc
            appendU32(UInt32(entry.payload.count), to: &out)
            appendU32(UInt32(entry.uncompressedSize), to: &out)
            appendU16(UInt16(nameData.count), to: &out)
            appendU16(0, to: &out)                   // extra
            appendU16(0, to: &out)                   // comment
            appendU16(0, to: &out)                   // disk number
            appendU16(0, to: &out)                   // internal attrs
            appendU32(0, to: &out)                   // external attrs
            appendU32(UInt32(offset), to: &out)
            out.append(nameData)
        }
        let directorySize = out.count - directoryOffset

        appendU32(0x06054b50, to: &out)              // EOCD signature
        appendU16(0, to: &out)
        appendU16(0, to: &out)
        appendU16(UInt16(entries.count), to: &out)
        appendU16(UInt16(entries.count), to: &out)
        appendU32(UInt32(directorySize), to: &out)
        appendU32(UInt32(directoryOffset), to: &out)
        appendU16(0, to: &out)                       // comment length
        return out
    }

    // MARK: - 测试

    func testStoredEntryRoundTrip() throws {
        let payload = Data("fake-jpeg-bytes".utf8)
        let zip = try ZipArchive(data: makeZip([
            TestEntry(name: "001.jpg", method: 0, payload: payload, uncompressedSize: payload.count),
        ]))
        XCTAssertEqual(zip.entries.count, 1)
        XCTAssertEqual(zip.entries.first?.name, "001.jpg")
        XCTAssertEqual(try zip.data(for: zip.entries[0]), payload)
    }

    func testDeflateEntryRoundTrip() throws {
        // "Hello MangaDock! " × 8 = 136 字节的 raw deflate（zlib wbits=-15 生成）
        let deflated = Data([
            0xf3, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0xf0, 0x4d, 0xcc, 0x4b, 0x4f,
            0x74, 0xc9, 0x4f, 0xce, 0x56, 0x54, 0xf0, 0x18, 0x18, 0x01, 0x00,
        ])
        let zip = try ZipArchive(data: makeZip([
            TestEntry(name: "002.jpg", method: 8, payload: deflated, uncompressedSize: 136),
        ]))
        let data = try zip.data(for: zip.entries[0])
        XCTAssertEqual(String(data: data, encoding: .utf8),
                       String(repeating: "Hello MangaDock! ", count: 8))
    }

    func testJunkEntriesFiltered() throws {
        let payload = Data([0xFF, 0xD8, 0xFF])
        let zip = try ZipArchive(data: makeZip([
            TestEntry(name: "folder/", method: 0, payload: Data(), uncompressedSize: 0),
            TestEntry(name: "__MACOSX/._001.jpg", method: 0, payload: payload, uncompressedSize: payload.count),
            TestEntry(name: ".DS_Store", method: 0, payload: payload, uncompressedSize: payload.count),
            TestEntry(name: "001.jpg", method: 0, payload: payload, uncompressedSize: payload.count),
        ]))
        XCTAssertEqual(zip.entries.map(\.name), ["001.jpg"])
    }

    func testNotAZipThrows() {
        XCTAssertThrowsError(try ZipArchive(data: Data("not a zip at all, just text".utf8)))
        XCTAssertThrowsError(try ZipArchive(data: Data()))
    }

    func testUnsupportedMethodThrows() throws {
        let zip = try ZipArchive(data: makeZip([
            TestEntry(name: "001.jpg", method: 99, payload: Data([1, 2, 3]), uncompressedSize: 3),
        ]))
        XCTAssertThrowsError(try zip.data(for: zip.entries[0]))
    }
}
