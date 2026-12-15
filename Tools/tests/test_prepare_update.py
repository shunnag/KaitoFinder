"""Filesystem transaction tests; crypto/tool success is mocked, never claimed here."""
import importlib.util
import pathlib
import plistlib
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location('prepare_update', pathlib.Path(__file__).resolve().parents[1] / 'prepare_update.py')
prepare_update = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prepare_update)


class PreparationTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='kaito-prepare-transaction-')
        self.addCleanup(temporary.cleanup)
        self.root = pathlib.Path(temporary.name).resolve()
        self.app = self.root / 'KaitoFinder.app'
        (self.app / 'Contents/MacOS').mkdir(parents=True)
        (self.app / 'Contents/MacOS/KaitoFinder').write_bytes(b'project-owned test bundle')
        with (self.app / 'Contents/Info.plist').open('wb') as target:
            plistlib.dump({'CFBundleIdentifier': 'com.shunnag.KaitoFinder', 'CFBundleShortVersionString': '1.2.3',
                          'CFBundleVersion': '42', 'SUFeedURL': prepare_update.FEED,
                          'SURequireSignedFeed': True, 'SUVerifyUpdateBeforeExtraction': True,
                          'SURequireFeedBundleIdentifier': True,
                          'SUPublicEDKey': 'test-public-key'}, target)
        self.feed_identifiers = ['com.shunnag.KaitoFinder']
        self.tools = self.root / 'tools'
        self.tools.mkdir()
        self.output = self.root / 'updates'
        self.notes = self.root / 'notes.md'
        self.notes.write_text('Project-owned release notes.\n')
        self.failure = None
        self.conflict = None
        self.visibility = []
        patcher = patch.object(prepare_update, 'run', self.tool)
        patcher.start()
        self.addCleanup(patcher.stop)

    def tool(self, *arguments):
        command = [str(value) for value in arguments]
        name = pathlib.Path(command[0]).name
        self.visibility.append(self.output.exists())
        if name == 'generate_keys':
            return 'test-public-key'
        if name in ('codesign', 'spctl', 'xcrun'):
            return ''
        if name == 'ditto':
            pathlib.Path(command[-1]).write_bytes(b'owned zip placeholder')
            self.fail_at('archive')
            return ''
        if name == 'generate_appcast':
            directory = pathlib.Path(command[-1])
            archive, = directory.glob('*.zip')
            prefix = command[command.index('--download-url-prefix') + 1]
            rss = ET.Element('rss')
            channel = ET.SubElement(rss, 'channel')
            for identifier in self.feed_identifiers:
                ET.SubElement(channel, prepare_update.SPARKLE + 'bundleIdentifier').text = identifier
            item = ET.SubElement(channel, 'item')
            ET.SubElement(item, prepare_update.SPARKLE + 'version').text = '42'
            ET.SubElement(item, 'enclosure', {'url': prefix + archive.name, 'length': str(archive.stat().st_size),
                                            prepare_update.SPARKLE + 'edSignature': 'mock-signature'})
            ET.ElementTree(rss).write(directory / 'appcast.xml')
            self.fail_at('appcast')
            return ''
        if name == 'sign_update':
            artifact = pathlib.Path(command[4])
            point = 'feed-signature' if artifact.name == 'appcast.xml' else 'archive-signature'
            self.fail_at(point)
            if point == 'archive-signature' and self.conflict:
                self.conflict()
            return ''
        raise AssertionError('Unexpected external tool: ' + repr(command))

    def fail_at(self, point):
        if self.failure == point:
            raise subprocess.CalledProcessError(1, point, stderr='simulated tool failure')
        if self.failure == 'interrupt' and point == 'archive-signature':
            raise KeyboardInterrupt()

    def prepare(self, notes=None):
        return prepare_update.prepare(self.app, self.tools, self.output, notes, 'test-account', test_only=True)

    def assert_no_staging(self):
        self.assertFalse([path.name for path in self.root.iterdir() if path.name.startswith('.kaitofinder-update-')])

    def previous_feed(self, versions):
        feed = self.root / 'previous-appcast.xml'
        rss = ET.Element('rss')
        channel = ET.SubElement(rss, 'channel')
        for build, version in versions:
            item = ET.SubElement(channel, 'item')
            ET.SubElement(item, prepare_update.SPARKLE + 'version').text = build
            ET.SubElement(item, prepare_update.SPARKLE + 'shortVersionString').text = version
        ET.ElementTree(rss).write(feed)
        return feed

    def test_requires_all_verification_settings_before_any_tool(self):
        path = self.app / 'Contents/Info.plist'
        valid = plistlib.loads(path.read_bytes())
        for setting in ['SURequireSignedFeed', 'SUVerifyUpdateBeforeExtraction', 'SURequireFeedBundleIdentifier']:
            for value in [None, False, 'true']:
                with self.subTest(setting=setting, value=value):
                    info = valid.copy()
                    if value is None:
                        del info[setting]
                    else:
                        info[setting] = value
                    path.write_bytes(plistlib.dumps(info))
                    with self.assertRaisesRegex(ValueError, setting):
                        self.prepare()
                    self.assertEqual(self.visibility, [])
                    self.assertFalse(self.output.exists())

    def test_generated_appcast_requires_one_matching_channel_identifier(self):
        expected = 'com.shunnag.KaitoFinder'
        for identifiers in [[], [''], ['com.example.Other'], [expected, expected], [expected, 'com.example.Other']]:
            with self.subTest(identifiers=identifiers):
                self.feed_identifiers = identifiers
                with self.assertRaisesRegex(ValueError, 'sparkle:bundleIdentifier'):
                    self.prepare()
                self.assertFalse(self.output.exists())
                self.assert_no_staging()

    def test_channel_identifier_must_be_namespaced_and_not_item_metadata(self):
        path = self.previous_feed([('41', '1.2.3')])
        tree = ET.parse(path)
        expected = 'com.shunnag.KaitoFinder'
        ET.SubElement(tree.find('channel'), 'bundleIdentifier').text = expected
        ET.SubElement(tree.find('channel/item'), prepare_update.SPARKLE + 'bundleIdentifier').text = expected
        tree.write(path)
        with self.assertRaisesRegex(ValueError, 'sparkle:bundleIdentifier'):
            prepare_update.appcast_channel(path, expected)

    def test_previous_appcast_checks_identifier_when_present(self):
        path = self.previous_feed([('41', '1.2.3')])
        tree = ET.parse(path)
        identifier = ET.SubElement(tree.find('channel'), prepare_update.SPARKLE + 'bundleIdentifier')
        identifier.text = 'com.example.Other'
        tree.write(path)
        with self.assertRaisesRegex(ValueError, 'sparkle:bundleIdentifier'):
            prepare_update.check_previous_appcast(path, '42', '1.2.3')
        identifier.text = 'com.shunnag.KaitoFinder'
        tree.write(path)
        prepare_update.check_previous_appcast(path, '42', '1.2.3')

    def test_previous_legacy_appcast_accepts_increased_build_and_same_marketing_version(self):
        previous = self.previous_feed([('9', '1.2.2'), ('41.0', '1.2.3')])
        archive, feed = prepare_update.prepare(self.app, self.tools, self.output, None, 'test-account',
                                               test_only=True, previous_appcast=previous)
        self.assertTrue(archive.is_file())
        self.assertTrue(feed.is_file())

    def test_previous_appcast_rejects_nonincreasing_build_before_any_tool(self):
        for build in ['42', '42.0.0', '43', '100']:
            with self.subTest(build=build):
                previous = self.previous_feed([('9', '1.0.0'), (build, '1.2.3')])
                with self.assertRaisesRegex(ValueError, 'CFBundleVersion must be strictly greater'):
                    prepare_update.prepare(self.app, self.tools, self.output, None, 'test-account',
                                           test_only=True, previous_appcast=previous)
                self.assertEqual(self.visibility, [], 'Version guard must run before signing or external tools')
                self.assertFalse(self.output.exists())
                self.assert_no_staging()

    def test_previous_appcast_rejects_marketing_downgrade_before_any_tool(self):
        previous = self.previous_feed([('41', '1.2.4')])
        with self.assertRaisesRegex(ValueError, 'CFBundleShortVersionString must not decrease'):
            prepare_update.prepare(self.app, self.tools, self.output, None, 'test-account',
                                   test_only=True, previous_appcast=previous)
        self.assertEqual(self.visibility, [])
        self.assertFalse(self.output.exists())

    def test_previous_appcast_rejects_missing_or_malformed_versions(self):
        for versions in [[], [('41', '')], [('oops', '1.2.3')]]:
            with self.subTest(versions=versions):
                previous = self.previous_feed(versions)
                with self.assertRaises(ValueError):
                    prepare_update.prepare(self.app, self.tools, self.output, None, 'test-account',
                                           test_only=True, previous_appcast=previous)
                self.assertEqual(self.visibility, [])

    def test_late_failure_leaves_no_final_output_and_same_destination_can_retry(self):
        for phase in ('archive', 'appcast', 'feed-signature', 'archive-signature'):
            with self.subTest(phase=phase):
                self.failure = phase
                with self.assertRaises(subprocess.CalledProcessError):
                    self.prepare(self.notes)
                self.assertFalse(self.output.exists(), 'A failed generation must not look like a prepared release')
                self.assert_no_staging()
        self.failure = None
        archive, feed = self.prepare(self.notes)
        self.assertTrue(archive.is_file())
        self.assertTrue(feed.is_file())

    def test_success_exposes_complete_output_only_after_all_checks(self):
        archive, feed = self.prepare(self.notes)
        self.assertFalse(any(self.visibility), 'The final path must stay absent while external verification is running')
        self.assertEqual(archive, self.output / 'KaitoFinder-1.2.3.zip')
        self.assertEqual(feed, self.output / 'appcast.xml')
        self.assertEqual({item.name for item in self.output.iterdir()},
                         {'KaitoFinder-1.2.3.zip', 'KaitoFinder-1.2.3.md', 'appcast.xml', 'TEST-ONLY-DO-NOT-PUBLISH.txt'})
        self.assertEqual(archive.read_bytes(), b'owned zip placeholder')
        self.assertEqual(archive.with_suffix('.md').read_bytes(), self.notes.read_bytes())
        self.assert_no_staging()

    def test_invalid_or_missing_notes_leave_no_output(self):
        invalid = self.root / 'notes.rst'
        invalid.write_text('Unsupported notes format')
        for notes in [invalid, self.root / 'missing.md']:
            with self.subTest(notes=notes.name):
                with self.assertRaises((ValueError, OSError)):
                    self.prepare(notes)
                self.assertFalse(self.output.exists())
                self.assert_no_staging()

    def test_interrupt_cleans_incomplete_output(self):
        self.failure = 'interrupt'
        with self.assertRaises(KeyboardInterrupt):
            self.prepare(self.notes)
        self.assertFalse(self.output.exists())
        self.assert_no_staging()

    def test_existing_output_is_preserved(self):
        self.output.mkdir()
        sentinel = self.output / 'existing-appcast.xml'
        sentinel.write_bytes(b'existing signed feed')
        with self.assertRaises((ValueError, FileExistsError)):
            self.prepare()
        self.assertEqual(sentinel.read_bytes(), b'existing signed feed')
        self.assertEqual(list(self.output.iterdir()), [sentinel])

    def test_dangling_output_symlink_is_not_followed(self):
        other = self.root / 'symlink-target'
        self.output.symlink_to(other, target_is_directory=True)
        with self.assertRaises((ValueError, FileExistsError)):
            self.prepare()
        self.assertTrue(self.output.is_symlink())
        self.assertFalse(other.exists())

    def test_output_inside_source_app_is_rejected_without_changing_it(self):
        original = {str(p.relative_to(self.app)): p.read_bytes() for p in self.app.rglob('*') if p.is_file()}
        alias = self.root / 'app-alias'
        alias.symlink_to(self.app, target_is_directory=True)
        for app in [self.app, alias]:
            self.output = app / 'Contents/generated-updates'
            with self.subTest(app=app.name):
                with self.assertRaises(ValueError):
                    self.prepare()
                self.assertEqual({str(p.relative_to(self.app)): p.read_bytes() for p in self.app.rglob('*') if p.is_file()}, original)

    def test_concurrent_directory_created_before_publish_is_preserved(self):
        sentinel = self.output / 'other-job.txt'
        def conflict():
            self.output.mkdir(exist_ok=True)
            sentinel.write_text('other job')
        self.conflict = conflict
        with self.assertRaises(FileExistsError):
            self.prepare()
        self.assertEqual({p.name for p in self.output.iterdir()}, {'other-job.txt'})
        self.assertEqual(sentinel.read_text(), 'other job')
        self.assert_no_staging()

    def test_even_empty_concurrent_directory_is_not_replaced(self):
        self.conflict = lambda: self.output.mkdir(exist_ok=True)
        with self.assertRaises(FileExistsError):
            self.prepare()
        self.assertTrue(self.output.is_dir())
        self.assertEqual(list(self.output.iterdir()), [])
        self.assert_no_staging()


if __name__ == '__main__':
    unittest.main()
