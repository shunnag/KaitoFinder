import Foundation
import Darwin

typealias Layout = ReferenceLayout

@inline(never)
func original(_ bytes: UnsafeRawBufferPointer) -> [UInt64] {
    var result = Layout.blockMagicPositions(in: bytes, baseBit: 0)
    result += Layout.endMagicPositions(in: bytes, baseBit: 0).map { $0 | (1 << 62) }
    var cursor = 0
    let last = bytes.count - Layout.headerLength
    while cursor <= last, let base = bytes.baseAddress,
          let found = memchr(base.advanced(by: cursor), Int32(Layout.signature[0]), last - cursor + 1) {
        let offset = base.distance(to: found)
        if Layout.isStreamStart(bytes, at: offset) { result.append(UInt64(offset) * 8 | (1 << 63)) }
        cursor = offset + 1
    }
    return result.sorted()
}

@inline(never)
func indexed(_ bytes: UnsafeRawBufferPointer) -> [UInt64] {
    Bzip2StreamLayout.markers(in: bytes, baseBit: 0).map { marker in
        switch marker.kind {
        case .block: return marker.bit
        case .end: return marker.bit | (1 << 62)
        case .stream: return marker.bit | (1 << 63)
        }
    }.sorted()
}

print("input\tsize\tmarkers\toriginalNS\tindexedNS")
for path in CommandLine.arguments.dropFirst() {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    data.withUnsafeBytes { raw in
        let reference = original(raw)
        precondition(reference == indexed(raw))
        var times = [[UInt64]](repeating: [], count: 2)
        for turn in 0..<8 {
            for variant in [turn % 2, 1 - turn % 2] {
                let start = DispatchTime.now().uptimeNanoseconds
                let actual = variant == 0 ? original(raw) : indexed(raw)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                precondition(actual == reference)
                times[variant].append(elapsed)
            }
        }
        print("\(URL(fileURLWithPath: path).lastPathComponent)\t\(raw.count)\t\(reference.count)\t\(times[0].sorted()[4])\t\(times[1].sorted()[4])")
    }
}
