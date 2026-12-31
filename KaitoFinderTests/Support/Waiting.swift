import AppKit
import XCTest

extension XCTestCase {
    /// `condition` が真になるまで、main actor を 5 ms ずつ譲りながら最大 `timeout` 待つ。
    /// 時間切れは呼び出し行の失敗として記録したうえで投げ、後続の assertion を連鎖させない。
    /// `condition` を最後の引数にしているので、`waitUntil(timeout: .seconds(5)) { … }` と書ける。
    @MainActor func waitUntil(timeout: Duration = .seconds(10), _ message: @autoclosure () -> String = "状態遷移が時間切れ",
                              file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        guard try await poll(timeout: timeout, condition) else {
            XCTFail(message(), file: file, line: line)
            throw WaitFailure.expired
        }
    }

    /// `waitUntil` と同じだが、調べる合間に main run loop も `mode` で少しずつ回す。sleep だけでは進まない AppKit の
    /// タイマーや event の処理と、main actor の仕事の両方が要る状態遷移に使う。
    @MainActor func waitUntil(pumpingRunLoop mode: RunLoop.Mode, timeout: Duration = .seconds(10),
                              _ message: @autoclosure () -> String = "状態遷移が時間切れ",
                              file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        guard try await poll(timeout: timeout, pumping: mode, condition) else {
            XCTFail(message(), file: file, line: line)
            throw WaitFailure.expired
        }
    }

    /// `condition` が `duration` のあいだ真であり続けることを、期限を過ぎた後の一度まで 5 ms ごとに調べる。「起きないこと」を
    /// 確かめる待ちに使い、途中で偽になれば呼び出し行の失敗として記録して投げる。
    @MainActor func assertStays(_ condition: () -> Bool, for duration: Duration,
                                _ message: @autoclosure () -> String = "待っている途中で状態が変わった",
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        guard try await poll(timeout: duration, { !condition() }) else { return }
        XCTFail(message(), file: file, line: line)
        throw WaitFailure.changed
    }

    /// テスト host が前面になるまで最大 `timeout` 待つ。協調的な前面化では host が前面になれない環境がある（ssh からの
    /// 起動など）ので、時間切れは失敗にせず `reason` を理由に skip する。`NSApp.activate()` は呼び出し側が先に済ませる。
    @MainActor func requireActiveApplication(_ reason: String = "テスト host が前面になれない環境では検証できない",
                                             timeout: Duration = .seconds(5),
                                             file: StaticString = #filePath, line: UInt = #line) async throws {
        guard try await poll(timeout: timeout, { NSApp.isActive }) else { throw XCTSkip(reason, file: file, line: line) }
    }

    /// `windows` の frame が `duration` のあいだ変わらなくなるまで待つ。ウインドウの伸縮や移動が終わった目安にする。
    /// まだ始まっていない変化と、frame に現れない変化（別プロセスが描く内容など）は分からない。起きるはずの変化は
    /// 先に `waitUntil` で待つ。
    @MainActor func waitUntilStable(_ windows: [NSWindow], for duration: Duration = .milliseconds(200),
                                    timeout: Duration = .seconds(10),
                                    file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntilStable(for: duration, timeout: timeout, file: file, line: line) { windows.map(\.frame) }
    }

    /// `value` が `duration` のあいだ同じ値を返し続けるまで待つ。
    @MainActor func waitUntilStable<Value: Equatable>(for duration: Duration = .milliseconds(200),
                                                      timeout: Duration = .seconds(10),
                                                      file: StaticString = #filePath, line: UInt = #line,
                                                      _ value: () -> Value) async throws {
        var last = value(), stableSince = ContinuousClock.now
        try await waitUntil(timeout: timeout, "\(duration) のあいだ落ち着く前に時間切れ: \(last)", file: file, line: line) {
            let current = value()
            if current != last {
                last = current
                stableSince = .now
            }
            return stableSince.duration(to: .now) >= duration
        }
    }

    /// シーン系のテストが使う `waitUntil` の別名（既定の 10 秒で待つ）。
    @MainActor func scenarioWait(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("シーンの状態遷移が時間切れ", file: file, line: line, predicate)
    }
}

private nonisolated enum WaitFailure: Error { case expired, changed }

/// `condition` を 5 ms ごとに調べ、真になれば true を、真にならないまま `timeout` が過ぎれば false を返す。
/// 期限を過ぎてからも必ず一度は調べる。`mode` を渡すと、調べる合間に main run loop も回す。
@MainActor private func poll(timeout: Duration, pumping mode: RunLoop.Mode? = nil,
                             _ condition: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while true {
        let isLast = ContinuousClock.now >= deadline
        if condition() { return true }
        if isLast { return false }
        if let mode { pumpMainRunLoop(mode) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// `RunLoop` を回す関数は非同期の文脈から直接呼べないので、同期の関数に包む。
@MainActor private func pumpMainRunLoop(_ mode: RunLoop.Mode) {
    _ = RunLoop.main.run(mode: mode, before: Date().addingTimeInterval(0.01))
}
