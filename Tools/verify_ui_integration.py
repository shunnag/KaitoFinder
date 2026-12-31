#!/usr/bin/env python3
"""Run real AppKit commands and recent-history relaunch checks in an isolated app."""

import argparse
import json
import pathlib
import plistlib
import re
import subprocess
import tempfile
import time
import uuid
import zipfile


def run(command, log, required_pass=None, suites=(), on_tick=None):
    print(f"Running {log.stem}; log: {log}", flush=True)
    with log.open("w") as output:
        with subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT) as result:
            try:
                while result.poll() is None:
                    if on_tick:
                        on_tick()
                    time.sleep(0.1)
            except BaseException:
                result.terminate()
                try:
                    result.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    result.kill()
                    result.wait()
                raise
    contents = log.read_text(errors="replace")
    missing_suite = any(not re.search(
        r"Test Suite '" + re.escape(suite) + r"' passed[^\n]*\n\s*Executed [1-9][0-9]* tests?, with 0 failures",
        contents) for suite in suites)
    if result.returncode or (required_pass and required_pass not in contents) or missing_suite:
        print("\n".join(contents.splitlines()[-60:]), flush=True)
        raise RuntimeError(f"Verification did not pass: {log}")


def configure_test_run(value, test_root, environment):
    """Keep __TESTROOT__ correct when saving the phase file beside its log."""
    if isinstance(value, str):
        return value.replace("__TESTROOT__", str(test_root))
    if isinstance(value, list):
        return [configure_test_run(item, test_root, environment) for item in value]
    if isinstance(value, dict):
        result = {key: configure_test_run(item, test_root, environment) for key, item in value.items()}
        if "TestBundlePath" in result:
            result.setdefault("EnvironmentVariables", {}).update(environment)
        return result
    return value


def add_derived_data_argument(parser, repository):
    """Share one build directory between the GUI drivers. Only the random bundle ID differs between their builds."""
    parser.add_argument("--derived-data", type=pathlib.Path, default=repository / "build/UIIntegrationDerivedData")


def build_for_testing(repository, derived, identifier, output):
    """Build the isolated app; return its test configuration and the products directory that __TESTROOT__ stands for."""
    run(["xcodebuild", "-project", str(repository / "KaitoFinder.xcodeproj"), "-scheme", "KaitoFinder",
         "-destination", "platform=macOS,arch=arm64", "-derivedDataPath", str(derived),
         "PRODUCT_BUNDLE_IDENTIFIER=" + identifier, "build-for-testing"], output / "build.log", "** TEST BUILD SUCCEEDED **")
    products = derived / "Build/Products"
    candidates = list(products.glob("KaitoFinder_*.xctestrun"))
    if len(candidates) != 1:
        raise RuntimeError(f"Expected one test configuration, found: {candidates}")
    return plistlib.loads(candidates[0].read_bytes()), products


def write_test_run(path, template, products, environment):
    path.write_bytes(plistlib.dumps(configure_test_run(template, products, environment)))


def answer_requests(request, command):
    """Return an on_tick that hands each request file to the command, then lets the waiting test go on."""
    def answer():
        if request.exists():
            subprocess.run([*command, str(request)], check=True)
            request.unlink()
            request.with_suffix(".done").touch()
    return answer


def module_cache(repository):
    """Keep compiled SDK modules between runs instead of building them in each output directory."""
    return ["-module-cache-path", str(repository / "build/ModuleCache")]


def require_unlocked_session(repository):
    result = subprocess.run([
        "swift", *module_cache(repository), str(repository / "Tools/verify_gui_session.swift"),
    ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if result.returncode:
        raise RuntimeError(result.stdout.strip())


def main():
    repository = pathlib.Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    add_derived_data_argument(parser, repository)
    parser.add_argument("--native-save-only", action="store_true", help="Run only the real Save button and format-switch checks")
    arguments = parser.parse_args()
    derived = arguments.derived_data.resolve()
    identifier = "com.shunnag.KaitoFinder.UIIntegrationVerification." + str(uuid.uuid4())
    output = repository / "build/UIIntegrationVerification" / identifier.rsplit(".", 1)[1]
    output.mkdir(parents=True)
    require_unlocked_session(repository)
    template, products = build_for_testing(repository, derived, identifier, output)

    def test(name, selection, environment, passed, native_save=False):
        require_unlocked_session(repository)
        request = output / "native-save-request.json"
        if native_save:
            environment["KAITOFINDER_NATIVE_SAVE_REQUEST"] = str(request)

        def press_requested_save():
            if not request.exists():
                return
            value = json.loads(request.read_text())
            request.unlink()
            action = subprocess.run([str(output / "press-verification-save"), str(value["pid"]), identifier,
                                     value["saveTitle"], json.dumps(value)], capture_output=True, text=True)
            print(action.stdout, end="", flush=True)
            print(action.stderr, end="", flush=True)
            # AX can time out while a successful Save closes its XPC panel.
            # Never press again: require the real XCTest completion/URL/content
            # assertions below to prove success. All other helper errors fail.
            timed_out_save = (not value.get("editOnly") and action.stderr.strip()
                             == "Cannot press the verification Save button: -25204")
            if action.returncode and timed_out_save:
                print("AX Save response timed out; requiring XCTest to verify the actual saved result.", flush=True)
            else:
                action.check_returncode()
            if value.get("editOnly"):
                request.with_suffix(".done").touch()

        path = output / (name + ".xctestrun")
        write_test_run(path, template, products, environment)
        command = ["xcodebuild", "test-without-building", "-xctestrun", str(path),
                   "-destination", "platform=macOS,arch=arm64"]
        command.extend("-only-testing:KaitoFinderTests/" + item for item in selection)
        try:
            run(command, output / (name + ".log"), passed, {item.split("/")[0] for item in selection},
                press_requested_save if native_save else None)
        finally:
            # Report a lost GUI session separately from a product assertion.
            require_unlocked_session(repository)

    if not arguments.native_save_only:
        test("commands", ["ApplicationCommandIntegrationTests", "RecentDocumentsMenuTests",
             "SoftwareUpdateTests", "ArchivePreferencesUITests", "ArchiveColumnsTests", "ArchiveViewOptionsTests",
             "ArchiveTabTests", "ArchiveTabSpringLoadingTests", "ArchiveDropIntegrationTests", "ArchiveConflictUITests",
             "ArchiveDocumentOpeningTests/testQuickLookForSelectedZIPRowSurvivesForegroundAsyncLoading",
             "ArchiveDocumentOpeningTests/testQuickLookForXZAndLegacyZstandardZIPRows",
             "ArchiveEntryControlsTests/testDelayedEditKeepsKeyWindowAndBlocksApplicationEventsExceptEscape",
             "ArchiveEntryControlsTests/testDelayedEditKeepsKeyWindowAndBlocksWindowEventsExceptEscape",
             "ArchiveEntryControlsTests/testSuspendedUndoAllowsWindowSelectionExceptWhileProgressSheetIsPending",
             "ArchivePasswordUITests/testPresentedSavePanelAnimatesEncryptionAndCancelsWithoutSaving",
             "ArchivePasswordUITests/testSavePanelSheetReversesAnimationAndCancelsDuringExpansion",
             "ArchivePasswordUITests/testSavePanelResizesWithoutSlidingContents",
             "ArchivePasswordUITests/testSavePanelReducedMotionChangesSizeWithoutAnimation",
             "ArchivePasswordUITests/testExpandedSavePanelRebasesAfterNativeResizeAndFitsTheScreen",
             "ArchivePasswordUITests/testExpandedSaveSheetKeepsItsButtonsOnScreenNearTheBottom",
             "ArchiveDisplayTests/testWindowChromeAndFirstRowRemainReadableAtMinimumSizeInBothAppearances"], {},
             "** TEST EXECUTE SUCCEEDED **")
    subprocess.run(["swiftc", str(repository / "Tools/press_verification_save.swift"),
                    "-o", str(output / "press-verification-save")], check=True)
    native_selection = ["ArchiveCreationUITests/testPresentedCompressedTarSavePanelAcceptsExactFilenameAndSwitchesFromEncryption",
                        "ArchiveCreationUITests/testPresentedSavePanelSwitchesEveryFormatWithoutDuplicatingExtensions",
                        "ArchiveCreationUITests/testPresentedSplitKeepsTheWholeExtensionThatWasHidden",
                        "ArchiveCreationUITests/testPresentedSplitSavePanelRenamesTheFirstVolumeAcrossChanges",
                        "ArchiveCreationUITests/testPresentedSavePanelPreservesSettingsAndCancellationAcrossFilenameChanges",
                        "ArchiveCreationUITests/testPresentedSavePanelPreservesTypedNamesAndConfirmsTheExactOverwrite"]
    test("native-save", native_selection,
         {}, "** TEST EXECUTE SUCCEEDED **", native_save=True)
    # AppKit keeps every save panel that was shown until the process ends, and accessibility slows down with
    # their number. Check the format pairs in several new processes instead of 400 panels in one.
    parts = 5
    for part in range(parts):
        test(f"native-save-formats-{part + 1}", ["ArchiveCreationUITests/testPresentedSavePanelSwitchesFormatsAfterEditingTheName"],
             {"KAITOFINDER_NATIVE_SAVE_PART": f"{part}/{parts}"}, "** TEST EXECUTE SUCCEEDED **", native_save=True)
    if arguments.native_save_only:
        print(f"Native Save verification passed. Logs: {output}", flush=True)
        return
    with tempfile.TemporaryDirectory(prefix="kaitofinder-recent-history-") as temporary:
        archive = pathlib.Path(temporary) / ("persistent-" + str(uuid.uuid4()) + ".zip")
        with zipfile.ZipFile(archive, "w") as file:
            file.writestr("note.txt", "Recent-history integration fixture")
        for phase in ("record", "reopen", "clear", "verify-cleared"):
            test(phase, ["RecentDocumentsPersistenceTests/testHistoryAcrossLaunches"], {
                "KAITOFINDER_RECENTS_PHASE": phase,
                "KAITOFINDER_RECENTS_BUNDLE_ID": identifier,
                "KAITOFINDER_RECENTS_ARCHIVE": str(archive),
            }, "RecentDocumentsPersistenceTests testHistoryAcrossLaunches]' passed")
    print(f"UI commands and all four recent-history launches passed. Logs: {output}", flush=True)


if __name__ == "__main__":
    main()
