import Compression
import Foundation

enum ProbeError: Error { case initialization, process, stalled, output, mismatch }

func transform(_ input: Data, codec: compression_algorithm, encode: Bool,
               width: Int, capacity: Int) throws -> Data {
    try input.withUnsafeBytes { source -> Data in
        let bytes = source.bindMemory(to: UInt8.self)
        guard let base = bytes.baseAddress, !bytes.isEmpty else { throw ProbeError.process }
        if width == 0 {
            var result = Data(count: capacity)
            let count = result.withUnsafeMutableBytes { target in
                let destination = target.bindMemory(to: UInt8.self).baseAddress!
                return encode ? compression_encode_buffer(destination, capacity, base, bytes.count, nil, codec)
                    : compression_decode_buffer(destination, capacity, base, bytes.count, nil, codec)
            }
            guard count > 0 && count < capacity else { throw ProbeError.output }
            result.count = count
            return result
        }
        var result = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: width)
        defer { buffer.deallocate() }
        var stream = compression_stream(dst_ptr: buffer, dst_size: width, src_ptr: base, src_size: 0, state: nil)
        let mode = encode ? COMPRESSION_STREAM_ENCODE : COMPRESSION_STREAM_DECODE
        guard compression_stream_init(&stream, mode, codec) == COMPRESSION_STATUS_OK else { throw ProbeError.initialization }
        defer { compression_stream_destroy(&stream) }
        var offset = 0
        while true {
            let available = min(width, bytes.count - offset)
            let finish = encode ? available == 0 : offset + available == bytes.count
            stream.src_ptr = base + offset
            stream.src_size = available
            stream.dst_ptr = buffer
            stream.dst_size = width
            let status = compression_stream_process(&stream, finish ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
            guard status != COMPRESSION_STATUS_ERROR, stream.src_size <= available, stream.dst_size <= width else {
                throw ProbeError.process
            }
            offset += available - stream.src_size
            result.append(buffer, count: width - stream.dst_size)
            if status == COMPRESSION_STATUS_END {
                guard offset == bytes.count else { throw ProbeError.process }
                return result
            }
            guard stream.src_size < available || stream.dst_size < width else { throw ProbeError.stalled }
        }
    }
}

let widths = [256, 64, 1024, 0].map { $0 * 1024 }
print("file\tbytes\tcodec\tdirection\twidth\tpacked\tidentical\tmedianNS\trunsNS")
for filename in CommandLine.arguments.dropFirst() {
    let path = URL(fileURLWithPath: filename)
    let bytes = try Data(contentsOf: path)
    for (name, codec) in [("brotli", COMPRESSION_BROTLI), ("lzfse", COMPRESSION_LZFSE)] {
        let bound = bytes.count + bytes.count / 8 + 65536
        let packed = try transform(bytes, codec: codec, encode: true, width: widths[0], capacity: bound)
        for encode in [true, false] {
            var times = [[UInt64]](repeating: [], count: widths.count)
            var sizes = [Int](repeating: 0, count: widths.count)
            var identical = [Bool](repeating: true, count: widths.count)
            for turn in 0...12 {
                for index in widths.indices {
                    let variant = (index + turn) % widths.count
                    let start = DispatchTime.now().uptimeNanoseconds
                    let result = try transform(encode ? bytes : packed, codec: codec, encode: encode,
                                               width: widths[variant], capacity: encode ? bound : bytes.count + 1)
                    let elapsed = DispatchTime.now().uptimeNanoseconds - start
                    let decoded = encode ? try transform(result, codec: codec, encode: false, width: widths[0],
                                                         capacity: bytes.count + 1) : result
                    guard decoded == bytes else { throw ProbeError.mismatch }
                    if encode && result != packed { identical[variant] = false }
                    sizes[variant] = encode ? result.count : packed.count
                    if turn > 0 { times[variant].append(elapsed) }
                }
            }
            for (index, width) in widths.enumerated() {
                let ordered = times[index].sorted()
                let median = (ordered[5] + ordered[6]) / 2
                let raw = times[index].map(String.init).joined(separator: ",")
                let direction = encode ? "write" : "read"
                print("\(path.lastPathComponent)\t\(bytes.count)\t\(name)\t\(direction)\t\(width)\t\(sizes[index])\t\(identical[index])\t\(median)\t\(raw)")
            }
        }
    }
}
