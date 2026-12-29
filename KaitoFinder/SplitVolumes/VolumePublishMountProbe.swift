import Foundation
import Synchronization

/// 止まった syscall は取り消せない。待ち時間に上限を設け、時間切れになった確認が 4 つ残っている間は新しい worker を始めない。
/// 上限に数えるのは時間切れだけ。健全な volume を同時に確認しているだけの要求は、互いを締め出さない。
/// 同じ root を再び調べるときは止まっている worker を使い回す。不完全な走査を、索引の項目を刈り込む根拠にしない。
nonisolated enum VolumePublishMountProbe {
    fileprivate struct Key: Hashable { let root: URL; let valueType: ObjectIdentifier }
    fileprivate final class Request: Sendable {
        let result = Mutex<Result<any Sendable, any Error>?>(nil)
        let finished = DispatchSemaphore(value: 0)
    }
    /// 使い回しと上限の範囲。アプリはプロセス全体で `shared` だけを使い、テストは他のテストの止まった worker から切り離すために分ける。
    final class Requests: Sendable {
        fileprivate struct State {
            /// worker が終わっていない要求。
            var pending: [Key: Request] = [:]
            /// そのうち、待ち手が時間切れになったもの。worker が終われば外れる。
            var timedOut: Set<Key> = []
        }
        fileprivate let state = Mutex(State())
        static let shared = Requests()
    }

    static func run<Value: Sendable>(root: URL, timeout: TimeInterval = 1, requests: Requests = .shared,
                    probe: @escaping @Sendable () throws -> Value) throws -> Value {
        let key = Key(root: root, valueType: ObjectIdentifier(Value.self))
        let (request, start) = try requests.state.withLock { state in
            if let existing = state.pending[key] { return (existing, false) }
            guard state.timedOut.count < 4 else { throw VolumePublishError.system(ETIMEDOUT) }
            let request = Request()
            state.pending[key] = request
            return (request, true)
        }
        if start {
            Thread.detachNewThread {
                let result: Result<any Sendable, any Error> = Result { try probe() }
                request.result.withLock { $0 = result }
                request.finished.signal()
                requests.state.withLock { $0.pending[key] = nil; _ = $0.timedOut.remove(key) }
            }
        }
        if request.result.withLock({ $0 == nil }) { _ = request.finished.wait(timeout: .now() + timeout) }
        guard let result = request.result.withLock({ $0 }) else {
            // 時間切れの直後に worker が終わっていれば、もう数えない。
            requests.state.withLock { if $0.pending[key] === request { _ = $0.timedOut.insert(key) } }
            throw VolumePublishError.system(ETIMEDOUT)
        }
        // 型は要求の鍵の一部。読み取りだけの別種の probe が結果を共有することはない。
        guard let value = try result.get() as? Value else { throw VolumePublishError.validationFailed }
        return value
    }
}
