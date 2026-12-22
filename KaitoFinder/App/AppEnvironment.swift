import Foundation

/// 起動のしかたを環境変数から一か所で判定する。
nonisolated enum AppEnvironment {
    /// XCTest の test host として起動したか。実ユーザーの作業領域・保管庫・Keychain に触れない判断に使う。
    static let isTestHost: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
    }()
}
