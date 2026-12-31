#!/bin/bash
set -euo pipefail

ci_paths() {
  # RUNNER_TEMP の差は artifact の manifest で検出する。異なれば実行しない。
  export KF_DERIVED_DATA="$RUNNER_TEMP/kaitofinder-dd"
  export KF_STAGE="$RUNNER_TEMP/kaitofinder-transfer"
}

require_xcode_27() {
  local kf_xcode_version
  sw_vers
  kf_xcode_version="$(xcodebuild -version)"
  printf '%s\n' "$kf_xcode_version"
  xcrun swift --version
  test "$(uname -m)" = arm64
  grep -Eq '^Xcode 27([.]|$)' <<< "$kf_xcode_version"
}

clone_siblings() {
  git clone --depth 1 --branch main https://github.com/shunnag/KaitoKit.git ../KaitoKit
  git clone --depth 1 --branch main https://github.com/shunnag/GyoshukuKit.git ../GyoshukuKit
  for repo in . ../KaitoKit ../GyoshukuKit; do
    printf '%s: ' "$repo"
    git -C "$repo" rev-parse HEAD
  done
}

require_fixture_tools() {
  for tool in 7zz xz zstd lz4; do test -x "/opt/homebrew/bin/$tool"; done
  7zz i 2>&1 | head -2 || true
  for tool in xz zstd lz4; do "$tool" --version 2>&1 | head -1 || true; done
}

build_tests() {
  require_xcode_27
  # stale bundle を使わない。呼び出し側でも build && test/package を必ず連結する。
  test ! -e "$KF_DERIVED_DATA"
  xcodebuild -project KaitoFinder.xcodeproj -scheme KaitoFinder -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$KF_DERIVED_DATA" \
    -clonedSourcePackagesDirPath "$RUNNER_TEMP/kaitofinder-packages" \
    -resultBundlePath "$RUNNER_TEMP/build.xcresult" \
    -onlyUsePackageVersionsFromResolvedFile MACOSX_DEPLOYMENT_TARGET=26.0 \
    build-for-testing 2>&1 | tee "$RUNNER_TEMP/build.log"
}

build_helpers() {
  local output="$1"
  mkdir -p "$output"
  xcrun swiftc -target arm64-apple-macos26.0 Tools/ci/check-session.swift -o "$output/check-session"
  xcrun clang -arch arm64 -mmacosx-version-min=26.0 -fobjc-arc -framework Foundation \
    Tools/ci/make-xctest-configuration.m -o "$output/make-xctest-configuration"
}

check_session() {
  csrutil status
  "$1/check-session"
}

test_with_scheme() {
  local line
  local args=()
  # 除外識別子と shard class は macOS 26 job と共通の Tools/ci/shards.py から取得する。
  python3 Tools/ci/shards.py xcodebuild-args --platform xcode-27 --shard "$1" --count "$2" > "$RUNNER_TEMP/xcode-27-test-args.txt"
  while IFS= read -r line; do args+=("$line"); done < "$RUNNER_TEMP/xcode-27-test-args.txt"
  test "${#args[@]}" -gt 0
  python3 Tools/ci/shards.py scope-env --scope "$3" > "$RUNNER_TEMP/xcode-27-scope.env"
  while IFS= read -r line; do export "TEST_RUNNER_$line"; done < "$RUNNER_TEMP/xcode-27-scope.env"
  export TEST_RUNNER_CI=1
  xcodebuild -project KaitoFinder.xcodeproj -scheme KaitoFinder -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$KF_DERIVED_DATA" \
    -clonedSourcePackagesDirPath "$RUNNER_TEMP/kaitofinder-packages" \
    -resultBundlePath "$RUNNER_TEMP/xcode-27.xcresult" \
    -parallel-testing-enabled NO -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 600 -maximum-test-execution-time-allowance 600 \
    "${args[@]}" \
    test-without-building 2>&1 | tee "$RUNNER_TEMP/xcode-27-tests.log"
  python3 Tools/ci/runtime.py guard "$RUNNER_TEMP/xcode-27-tests.log"
}

enumerate_tests() {
  local runs=("$KF_DERIVED_DATA"/Build/Products/KaitoFinder_*.xctestrun)
  test "${#runs[@]}" -eq 1
  test -f "${runs[0]}"
  xcodebuild test-without-building -xctestrun "${runs[0]}" \
    -destination 'platform=macOS,arch=arm64' \
    -resultBundlePath "$RUNNER_TEMP/test-enumeration.xcresult" \
    -enumerate-tests -test-enumeration-style flat -test-enumeration-format json \
    -test-enumeration-output-path "$1" 2>&1 | tee "$RUNNER_TEMP/test-enumeration.log"
}
