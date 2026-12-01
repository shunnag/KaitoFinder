import Darwin
import Foundation
import KaitoKit
import Synchronization

/// One budget for an extraction, including independent GCD workers.
nonisolated final class ExtractionOutputBudget: Sendable {
    struct File {
        let device: dev_t
        let maximum: UInt64
        let isStaged: Bool
        var size: UInt64 = 0
    }

    private struct Volume {
        let reserve: UInt64
        let maximum: UInt64
        var pending: UInt64 = 0
        /// 直前の fstatvfs で確認した余裕のうち、再照会を省略できる安全な予算。
        /// 余裕が headroomCacheThreshold 未満のときは 0 を保ち、毎回 available(fd) を照会する。
        var cachedHeadroom: UInt64 = 0
    }

    /// 余裕が十分ある大容量ボリュームでのみ fstatvfs をまとめて省略する閾値と1回あたりの再照会間隔。
    private static let headroomCacheThreshold: UInt64 = 4 << 20
    private static let headroomCacheWindow: UInt64 = 4 << 20

    private struct State {
        var archiveRemaining: UInt64
        var totalRemaining: UInt64
        var volumes: [dev_t: Volume] = [:]
    }

    private let state: Mutex<State>
    private let available: @Sendable (Int32) throws -> UInt64
    private let maximum: @Sendable (Int32) throws -> UInt64?

    init(archiveLimit: UInt64, totalLimit: UInt64 = FinderArchiveLimits.total,
         available: @escaping @Sendable (Int32) throws -> UInt64 = ExtractionVolume.availableBytes,
         maximum: @escaping @Sendable (Int32) throws -> UInt64? = ExtractionVolume.maximumFileSize) {
        state = Mutex(State(archiveRemaining: archiveLimit, totalRemaining: totalLimit))
        self.available = available
        self.maximum = maximum
    }

    private func reserve(for free: UInt64) -> UInt64 { min(1 << 30, free / 20) }

    private static func cachedHeadroom(for usable: UInt64) -> UInt64 {
        usable >= headroomCacheThreshold ? min(headroomCacheWindow, usable / 8) : 0
    }

    private func volume(on fd: Int32, device: dev_t, free: UInt64, state: inout State) throws -> Volume {
        if let existing = state.volumes[device] { return existing }
        let value = Volume(reserve: reserve(for: free), maximum: min(try maximum(fd) ?? .max, FinderArchiveLimits.entry))
        state.volumes[device] = value
        return value
    }

    func usableCapacity(on fd: Int32) throws -> UInt64 {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ExtractionFailure.system(errno) }
        return try state.withLock { state in
            let free = try available(fd)
            let volume = try volume(on: fd, device: info.st_dev, free: free, state: &state)
            let capacity = free >= volume.reserve ? free - volume.reserve : 0
            let usable = capacity >= volume.pending ? capacity - volume.pending : 0
            state.volumes[info.st_dev]!.cachedHeadroom = Self.cachedHeadroom(for: usable)
            return capacity
        }
    }

    @discardableResult
    private func checkSpace(_ count: UInt64, available: UInt64, volume: Volume) throws -> UInt64 {
        guard available >= volume.reserve, available - volume.reserve >= volume.pending else {
            throw ExtractionFailure.system(ENOSPC)
        }
        let usable = available - volume.reserve - volume.pending
        guard count <= usable else { throw ExtractionFailure.system(ENOSPC) }
        return usable
    }

    func begin(on fd: Int32, declared: UInt64, isStaged: Bool) throws -> File {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ExtractionFailure.system(errno) }
        return try state.withLock { state in
            guard declared <= state.totalRemaining, isStaged || declared <= state.archiveRemaining else {
                throw KaitoError.limitExceeded("extraction output")
            }
            if let existing = state.volumes[info.st_dev], declared <= existing.maximum,
               existing.cachedHeadroom > existing.pending,
               declared <= existing.cachedHeadroom - existing.pending {
                return File(device: info.st_dev, maximum: existing.maximum, isStaged: isStaged)
            }
            let free = try available(fd)
            let volume = try volume(on: fd, device: info.st_dev, free: free, state: &state)
            guard declared <= volume.maximum else { throw ExtractionFailure.system(EFBIG) }
            let usable = try checkSpace(declared, available: free, volume: volume)
            state.volumes[info.st_dev]!.cachedHeadroom = Self.cachedHeadroom(for: usable)
            return File(device: info.st_dev, maximum: volume.maximum, isStaged: isStaged)
        }
    }

    /// Pending bytes cover writes admitted on this device that have not returned yet.
    func writing(_ bytes: Int, on fd: Int32, file: inout File, body: () throws -> Void) throws {
        let count = UInt64(bytes)
        guard count <= file.maximum - file.size else { throw ExtractionFailure.system(EFBIG) }
        let device = file.device
        try state.withLock { state in
            guard count <= state.totalRemaining, file.isStaged || count <= state.archiveRemaining else {
                throw KaitoError.limitExceeded("extraction output")
            }
            if state.volumes[device]!.cachedHeadroom >= count && state.volumes[device]!.cachedHeadroom > 0 {
                state.volumes[device]!.cachedHeadroom -= count
            } else {
                let usable = try checkSpace(count, available: available(fd), volume: state.volumes[device]!)
                state.volumes[device]!.cachedHeadroom = Self.cachedHeadroom(for: usable - count)
            }
            state.volumes[device]!.pending += count
            state.totalRemaining -= count
            if !file.isStaged { state.archiveRemaining -= count }
        }
        defer { state.withLock { $0.volumes[device]!.pending -= count } }
        try body()
        file.size += count
    }
}
