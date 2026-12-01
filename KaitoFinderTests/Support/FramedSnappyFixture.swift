import Foundation

/// framed Snappy の stream を、非圧縮チャンク（type 0x01）だけで組み立てる。
/// 書き手のない形式なので、読み取りの試験はこの stream と、各チャンクに付けたマスク済み CRC32C で確かめる。
nonisolated enum FramedSnappyFixture {
    static let streamIdentifier = Data([0xFF, 0x06, 0x00, 0x00, 0x73, 0x4E, 0x61, 0x50, 0x70, 0x59])
    /// 非圧縮チャンク一つに入る最大のデータ長。
    static let maximumChunk = 65_536

    static func frame(_ data: Data) -> Data {
        var output = streamIdentifier
        var offset = data.startIndex
        repeat {
            let end = min(data.endIndex, offset + maximumChunk)
            let chunk = data[offset..<end]
            let length = UInt32(chunk.count + 4)
            // チャンク長は 3 バイトの little endian。
            output.append(contentsOf: [0x01, UInt8(length & 0xFF), UInt8((length >> 8) & 0xFF), UInt8((length >> 16) & 0xFF)])
            let masked = maskedCRC32C(chunk)
            output.append(contentsOf: [UInt8(masked & 0xFF), UInt8((masked >> 8) & 0xFF),
                                       UInt8((masked >> 16) & 0xFF), UInt8((masked >> 24) & 0xFF)])
            output.append(chunk)
            offset = end
        } while offset < data.endIndex
        return output
    }

    /// Castagnoli CRC32C を framing format の規則でマスクする。
    static func maskedCRC32C(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0x82F6_3B78 : crc >> 1 }
        }
        crc = ~crc
        return ((crc >> 15) | (crc << 17)) &+ 0xA282_EAD8
    }
}
