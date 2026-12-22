import AppKit
import XCTest

extension XCTestCase {
    /// `condition` が真になるまで、main actor を 5 ms ずつ譲りながら最大 `timeout` 待つ。
    /// 時間切れは呼び出し行の失敗として記録したうえで投げ、後続の assertion を連鎖させない。
    /// `condition` を最後の引数にしているので、`waitUntil(timeout: .seconds(5)) { … }` と書ける。
    @MainActor func waitUntil(timeout: Duration = .seconds(10), _ message: @autoclosure () -> String = "状態遷移が時間切れ",
                              file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), message(), file: file, line: line)
        guard condition() else { throw WaitTimeout.expired }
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

private nonisolated enum WaitTimeout: Error { case expired }
