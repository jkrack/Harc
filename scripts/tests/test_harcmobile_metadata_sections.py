"""Offline regression fixtures execute the production metadata helpers and gate."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts/preflight-harcmobile-app-store.sh'
CURRENT = (ROOT / 'docs/app-store/harcmobile-metadata.md').read_text()
URLS = '''
## URLs
- Support URL: <https://github.com/jkrack/Harc/blob/main/docs/support/harcmobile-support.md>
- Privacy Policy URL: <https://github.com/jkrack/Harc/blob/main/docs/privacy/harc-mobile-privacy-policy.md>
'''
FIELDS = {'Name': 'Fixture: Recorder', 'Subtitle': 'Test recording',
          'Promotional text': 'Record privately.', 'Description': 'Private recorder.\n\n- Offline capture',
          'Keywords': 'meeting,recorder', 'Review notes': 'Open the offline sample.'}
REQUIRED = ('Name', 'Description', 'Keywords', 'Review notes')


def deck(fields):
    values = (fields.get(key, '').strip() for key in FIELDS)
    digest = hashlib.sha256(b''.join(value.encode() + b'\0' for value in values)).hexdigest()
    return ('\n\n'.join('**' + key + '**\n' + value for key, value in fields.items())
            + '\n' + URLS + f'Approved copy SHA-256: `{digest}`\n')


class MetadataSectionsTests(unittest.TestCase):
    def run_gate(self, copy, submission=None):
        source = SCRIPT.read_text()
        helpers = source[source.index('PUBLIC_SUPPORT_URL='):source.index('\necho "==> HarcMobile repository preflight"')]
        gate = source[source.index('REFERENCE="$REPO_ROOT/docs/app-store'):source.index('\nif [[ -n "$SCREENSHOTS_DIR"')]
        with tempfile.TemporaryDirectory(prefix='harc-metadata-') as scratch:
            root = Path(scratch)
            path = root / 'docs/app-store/harcmobile-metadata.md'
            path.parent.mkdir(parents=True)
            if copy is not None:
                path.write_text(copy)
            private = root / 'private copy.md'
            if submission is not None:
                private.write_text(submission)
            support = root / 'docs/support/harcmobile-support.md'
            support.parent.mkdir(parents=True)
            support.write_text('Email [support@cloudarchitech.com](mailto:support@cloudarchitech.com).\n')
            harness = 'set -u\nFAILURES=0\nevidence() { echo "EVID $1"; }\npass() { echo "PASS $1"; }\nfail() { echo "OPEN $1"; FAILURES=$((FAILURES+1)); }\n'
            return subprocess.run(['bash', '-c', harness + helpers + gate + '\nexit "$FAILURES"'],
                                  env=dict(os.environ, REPO_ROOT=str(root),
                                           SUBMISSION_METADATA=str(private) if submission is not None else ''),
                                  capture_output=True, text=True)

    def assert_valid(self, copy):
        result = self.run_gate(copy)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def assert_invalid(self, copy, message):
        result = self.run_gate(copy)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stdout)

    def test_current_copy(self):
        result = self.run_gate(CURRENT)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('matches approved copy', result.stdout)
        self.assertIn('description 1122/4000', result.stdout)
        self.assertIn('1149/4000 bytes', result.stdout)
        self.assertEqual(self.run_gate(CURRENT, CURRENT).returncode, 0)

    def test_checked_in_fields_cannot_drift_or_drop_the_digest(self):
        for field in FIELDS:
            with self.subTest(field=field):
                marker = '**' + field + '**\n'
                self.assert_invalid(CURRENT.replace(marker, marker + 'Changed '), 'differs from approved copy')
        self.assert_invalid(CURRENT.replace('Approved copy SHA-256:', 'Removed:'), 'differs from approved copy')

    def test_soft_wraps_preserve_paragraphs_and_numbered_steps(self):
        fields = dict(FIELDS, **{'Review notes': 'Open sample.\n\n1. Play audio.\n2. Open privacy.'})
        wrapped = deck(fields).replace('Play audio.', 'Play\n   audio.')
        self.assert_valid(wrapped)
        for changed in (wrapped.replace('\n2.', ' 2.'), wrapped.replace('\n\n1.', '\n1.')):
            self.assert_invalid(changed, 'differs from approved copy')

    def test_private_copy_requires_all_six_approved_values_without_printing_them(self):
        reference = deck(FIELDS)
        result = self.run_gate(reference, deck(FIELDS))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('matches approved copy', result.stdout)
        for field in FIELDS:
            with self.subTest(field=field):
                result = self.run_gate(reference, deck(dict(FIELDS, **{field: 'changed private text'})))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('differs from approved copy', result.stdout)
                self.assertNotIn('changed private text', result.stdout + result.stderr)

    def test_current_urls_cannot_be_missing_duplicated_or_redirected(self):
        for field in ('Support URL', 'Privacy Policy URL'):
            line, = [line for line in CURRENT.splitlines() if line.startswith('- ' + field + ':')]
            for replacement in ('', line + '\n' + line, line.replace('.md>', '.md.old>')):
                with self.subTest(field=field, replacement=replacement):
                    self.assert_invalid(CURRENT.replace(line, replacement), field)

    def test_minimal_required_copy_without_optional_fields(self):
        self.assert_valid(deck({key: FIELDS[key] for key in REQUIRED}))

    def test_blank_optional_fields(self):
        self.assert_valid(deck(dict(FIELDS, Subtitle=' \t', **{'Promotional text': ''})))

    def test_missing_deck(self):
        self.assert_invalid(None, 'metadata deck is missing')

    def test_missing_required_sections(self):
        for field in REQUIRED:
            with self.subTest(field=field):
                self.assert_invalid(deck({k: v for k, v in FIELDS.items() if k != field}), 'missing metadata section: ' + field)

    def test_blank_required_sections(self):
        for field in REQUIRED:
            for blank in ('', ' \t\n \t'):
                with self.subTest(field=field, blank=blank):
                    self.assert_invalid(deck(dict(FIELDS, **{field: blank})), 'blank metadata section: ' + field)

    def test_duplicate_sections(self):
        for field in FIELDS:
            with self.subTest(field=field):
                self.assert_invalid(deck(FIELDS) + '\n**' + field + '**\nOther', 'duplicate metadata section: ' + field)

    def test_malformed_required_markers(self):
        for field in REQUIRED:
            for marker in ('*' + field + '*', '**' + field + '*', '## ' + field, '**' + field + '**:'):
                with self.subTest(field=field, marker=marker):
                    self.assert_invalid(deck(FIELDS).replace('**' + field + '**', marker), 'metadata section')

    def test_malformed_duplicate_cannot_hide_behind_valid_field(self):
        for marker in ('*Name*', '**Name**:'):
            with self.subTest(marker=marker):
                self.assert_invalid(deck(FIELDS) + '\n' + marker + '\nOther', 'malformed metadata section: Name')

    def test_single_line_fields_reject_extra_value_lines(self):
        for field in ('Name', 'Subtitle', 'Keywords'):
            with self.subTest(field=field):
                self.assert_invalid(deck(dict(FIELDS, **{field: 'one\ntwo'})), 'must be a single line: ' + field)

    def test_limits_still_enforced(self):
        for field, size in [('Name', 31), ('Subtitle', 31), ('Promotional text', 171), ('Description', 4001), ('Keywords', 101), ('Review notes', 4001)]:
            with self.subTest(field=field):
                self.assert_invalid(deck(dict(FIELDS, **{field: 'x' * size})), 'limit' if field != 'Review notes' else '1-4000 bytes')

    def test_utf8_keyword_limit_is_bytes(self):
        self.assert_invalid(deck(dict(FIELDS, Keywords='é' * 51)), '102/100 bytes')

    def test_exact_limits_and_multiline_description(self):
        self.assert_valid(deck(dict(FIELDS, Name='n' * 30, Subtitle='s' * 30,
                                    **{'Promotional text': 'p' * 170, 'Description': 'd' * 4000,
                                       'Keywords': 'k' * 100, 'Review notes': 'r' * 4000})))

    def test_bullets_and_emphasis_are_nonblank_body_content(self):
        for field in ('Description', 'Review notes', 'Promotional text'):
            for body in ('* Offline capture', '  * Offline capture', '*Private* recording',
                         '**Offline capture**', '#Offline capture', '####### Capture', '    # Capture'):
                with self.subTest(field=field, body=body):
                    self.assert_valid(deck(dict(FIELDS, **{field: body})))

    def test_bullets_and_emphasis_cannot_hide_overlong_content(self):
        for field, limit in (('Description', 4000), ('Review notes', 4000),
                             ('Promotional text', 170)):
            for prefix in ('* ', '  * ', '*Private* ', '**Private** ', '#hashtag ', '####### ', '    # '):
                with self.subTest(field=field, prefix=prefix):
                    body = 'Short intro\n' + prefix + 'x' * (limit + 1)
                    self.assert_invalid(deck(dict(FIELDS, **{field: body})),
                                        '1-4000 bytes' if field == 'Review notes' else 'product-page limit')

    def test_markdown_heading_ends_body_without_consuming_later_prose(self):
        copy = deck(dict(FIELDS, Description='Short intro'))
        self.assert_valid(copy.replace('Short intro', 'Short intro\n\n### Other section\n' + 'x' * 4001))

    def test_future_update_field_still_bounds_keywords(self):
        copy = deck(FIELDS).replace('**Review notes**',
                                   "**What's New (future updates; not entered for the first version)**\nFuture copy\n\n**Review notes**")
        self.assert_valid(copy)

    def test_trailing_whitespace_and_crlf(self):
        self.assert_valid(deck(FIELDS).replace('**\n', '**  \n').replace('\n', '\r\n'))


if __name__ == '__main__':
    unittest.main()
