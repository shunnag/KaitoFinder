#!/usr/bin/env python3
"""Build an isolated app, exercise the preview pane, and capture only its windows."""
import json
import argparse
import pathlib
import subprocess
import uuid

from verify_ui_integration import (add_derived_data_argument, answer_requests, build_for_testing,
                                   require_unlocked_session, run, write_test_run)


def main():
    repository = pathlib.Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    add_derived_data_argument(parser, repository)
    parser.add_argument("--preview-only", action="store_true", help="Run only the preview pane tests and captures")
    arguments = parser.parse_args()
    identifier = "com.shunnag.KaitoFinder.PreviewVerification." + str(uuid.uuid4())
    output = repository / "build/PreviewVerification" / identifier.rsplit(".", 1)[1]
    output.mkdir(parents=True)
    require_unlocked_session(repository)
    helper = output / "capture-preview"
    subprocess.run(["swiftc", "-parse-as-library", str(repository / "Tools/capture_preview_sidebar.swift"),
                    "-o", str(helper)], check=True)
    template, products = build_for_testing(repository, arguments.derived_data.resolve(), identifier, output)
    request = output / "capture-request.json"
    test_run = output / "preview.xctestrun"
    write_test_run(test_run, template, products, {
        "KAITOFINDER_PREVIEW_CAPTURE_REQUEST": str(request),
        "KAITOFINDER_SNAPSHOT_DIR": str(output / "snapshots"),
    })
    suites = ["ArchivePreviewSidebarTests", "ArchiveDisplayTests", "QuickLookOpenTests", "ArchiveThumbnailTests",
              "ApplicationCommandIntegrationTests", "ArchiveTabTests", "LayoutOverflowTests"]
    if arguments.preview_only:
        suites = ["ArchivePreviewSidebarTests"]
    command = ["xcodebuild", "test-without-building", "-xctestrun", str(test_run),
               "-destination", "platform=macOS,arch=arm64", "-parallel-testing-enabled", "NO",
               "-resultBundlePath", str(output / "preview.xcresult")]
    command.extend("-only-testing:KaitoFinderTests/" + suite for suite in suites)
    try:
        run(command, output / "preview.log", "** TEST EXECUTE SUCCEEDED **", set(suites),
            answer_requests(request, [str(helper)]))
    finally:
        require_unlocked_session(repository)
    expected = {"preview-off", "preview-empty", "preview-image-light", "preview-image-dark", "preview-text",
                "preview-pdf", "preview-minimum", "preview-hidden", "preview-resized"}
    assert {path.stem for path in (output / "captures").glob("*.png")} == expected
    (output / "result.json").write_text(json.dumps({"bundle": identifier, "captures": sorted(expected)}, indent=2) + "\n")
    print("Preview sidebar verification passed:", output, flush=True)


if __name__ == "__main__":
    main()
