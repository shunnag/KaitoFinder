#!/usr/bin/env python3
"""Exercise Finder-style input with real mouse events in an isolated test app."""
import argparse
import json
import pathlib
import subprocess
import uuid

from verify_ui_integration import (add_derived_data_argument, answer_requests, build_for_testing,
                                   require_unlocked_session, run, write_test_run)


def main():
    root = pathlib.Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    add_derived_data_argument(parser, root)
    parser.add_argument('--focused', action='store_true', help='Run only the Finder interaction tests')
    args = parser.parse_args()
    output = root / 'build/FinderInteractionVerification' / str(uuid.uuid4())
    output.mkdir(parents=True)
    identifier = 'com.shunnag.KaitoFinder.FinderInteractionVerification.' + output.name
    require_unlocked_session(root)
    helper = output / 'drive-finder-interactions'
    subprocess.run(['swiftc', '-parse-as-library', str(root / 'Tools/drive_finder_interactions.swift'), '-o', str(helper)], check=True)
    template, products = build_for_testing(root, args.derived_data.resolve(), identifier, output)
    request = output / 'input-request.json'
    path = output / 'finder.xctestrun'
    write_test_run(path, template, products, {
        'KAITOFINDER_FINDER_INPUT_REQUEST': str(request), 'KAITOFINDER_SNAPSHOT_DIR': str(output / 'snapshots')})
    suites = ['ArchiveFinderInteractionTests']
    if not args.focused:
        suites += ['ArchiveEntryControlsTests', 'ArchiveEntryDeleteTests', 'ArchiveEntryRenameTests',
                   'ArchiveEntryMoveDragTests', 'ArchivePreferencesTests', 'ArchivePreferencesUITests',
                   'ApplicationCommandIntegrationTests', 'ArchiveDropIntegrationTests', 'ArchiveTabSpringLoadingTests',
                   'ArchivePreviewSidebarTests', 'LayoutOverflowTests', 'QuickLookOpenTests']
    command = ['xcodebuild', 'test-without-building', '-xctestrun', str(path), '-destination', 'platform=macOS,arch=arm64',
               '-parallel-testing-enabled', 'NO', '-resultBundlePath', str(output / 'finder.xcresult')]
    command += ['-only-testing:KaitoFinderTests/' + suite for suite in suites]
    try:
        run(command, output / 'finder.log', '** TEST EXECUTE SUCCEEDED **', set(suites),
            answer_requests(request, [str(helper)]))
    finally:
        require_unlocked_session(root)
    (output / 'result.json').write_text(json.dumps({'bundle': identifier, 'suites': suites}, indent=2) + '\n')
    print('Finder interaction verification passed:', output, flush=True)


if __name__ == '__main__':
    main()
