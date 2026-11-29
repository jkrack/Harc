"""Check cache trust boundaries without executing a build or cache action."""
import ast
import pathlib
import re
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / '.github/workflows/ci.yml'
CACHE_ACTION = '0057852bfaa89a56745cba8c7296529d2fc39830'
LANES = {'build': 'package', 'macos': 'macos', 'mobile-configuration': 'mobile'}


def job_source(workflow, name):
    match = re.search(rf'(?ms)^  {re.escape(name)}:\n(.*?)(?=^  [\w-]+:\n|\Z)', workflow)
    if match is None:
        raise AssertionError(f'Missing CI job: {name}')
    return match.group(1)


def step_sources(job):
    return re.findall(r'(?ms)^      - .*?(?=^      - |\Z)', job)


def step_with(steps, text):
    matches = [step for step in steps if text in step]
    if len(matches) != 1:
        raise AssertionError(f'Expected one step containing {text!r}, found {len(matches)}')
    return matches[0]


def field_value(step, name, indentation=8):
    """Read a scalar or literal block at a known workflow indentation."""
    lines = step.splitlines()
    prefix = ' ' * indentation + name + ':'
    for index, line in enumerate(lines):
        if not line.startswith(prefix):
            continue
        value = line[len(prefix):].strip()
        if value not in ('|', '>', '>-', '|-'):
            return value.strip('\"\'')
        collected = []
        for following in lines[index + 1:]:
            if following.strip() and len(following) - len(following.lstrip()) <= indentation:
                break
            if following.strip():
                collected.append(following.strip())
        return '\n'.join(collected)
    return None


def cache_publication_allowed(condition, *, successful, event, same_repository):
    """Evaluate only the small boolean grammar used by the cache write policy."""
    expression = condition.strip().removeprefix('${{').removesuffix('}}').strip()
    for pattern, value in (
        (r'success\(\)', successful),
        (r"github\.event_name\s*==\s*'push'", event == 'push'),
        (r'github\.event\.pull_request\.head\.repo\.full_name\s*==\s*github\.repository',
         same_repository),
    ):
        expression = re.sub(pattern, str(value), expression)
    expression = expression.replace('&&', ' and ').replace('||', ' or ')

    def evaluate(node):
        if isinstance(node, ast.Constant) and type(node.value) is bool:
            return node.value
        if isinstance(node, ast.BoolOp):
            values = [evaluate(value) for value in node.values]
            if isinstance(node.op, ast.And):
                return all(values)
            if isinstance(node.op, ast.Or):
                return any(values)
        raise AssertionError(f'Unexpected cache-write policy expression: {condition}')

    return evaluate(ast.parse(expression, mode='eval').body)


class CIBuildCacheWorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow = WORKFLOW.read_text()
        cls.jobs = {lane: job_source(cls.workflow, job) for job, lane in LANES.items()}

    def test_each_lane_restores_and_saves_one_pinned_cache(self):
        for lane, job in self.jobs.items():
            with self.subTest(lane=lane):
                steps = step_sources(job)
                restore = step_with(steps, 'uses: actions/cache/restore@')
                save = step_with(steps, 'uses: actions/cache/save@')
                self.assertIn('uses: actions/cache/restore@' + CACHE_ACTION, restore)
                self.assertIn('uses: actions/cache/save@' + CACHE_ACTION, save)
                self.assertEqual(field_value(restore, 'id'), lane + '_cache')
                self.assertNotIn('uses: actions/cache@', job)
                # The helper's compatible prefix includes the lane/toolchain/
                # SDK/dependency boundary. No broader fallback belongs here.
                self.assertEqual(field_value(restore, 'key', 10),
                                 '${{ steps.' + lane + '_cache_key.outputs.key }}')
                self.assertEqual(field_value(save, 'key', 10),
                                 '${{ steps.' + lane + '_cache_key.outputs.key }}')
                self.assertEqual(field_value(restore, 'restore-keys', 10),
                                 '${{ steps.' + lane + '_cache_key.outputs.prefix }}')

    def test_cache_paths_are_lane_owned_and_exclude_execution_evidence(self):
        for lane, job in self.jobs.items():
            expected = {'.ci-cache/' + lane}
            if lane == 'macos':
                expected.add('.build-daemon')
            for action in ('restore', 'save'):
                with self.subTest(lane=lane, action=action):
                    step = step_with(step_sources(job), 'uses: actions/cache/' + action + '@')
                    self.assertEqual(set(field_value(step, 'path', 10).splitlines()), expected)

    def test_keys_and_source_timestamps_are_restored_before_fresh_builds(self):
        build_names = {'package': 'Build package tests', 'macos': 'Build macOS app and tests',
                       'mobile': 'Bounded mobile configuration tests'}
        for lane, job in self.jobs.items():
            with self.subTest(lane=lane):
                steps = step_sources(job)
                key = step_with(steps, 'ci-build-cache.py key --lane ' + lane)
                restore = step_with(steps, 'uses: actions/cache/restore@')
                timestamps = step_with(steps, 'ci-build-cache.py restore --lane ' + lane)
                build = step_with(steps, '- name: ' + build_names[lane])
                self.assertEqual(field_value(key, 'id'), lane + '_cache_key')
                select_xcode = step_with(steps, '- name: Select Xcode')
                self.assertLess(steps.index(select_xcode), steps.index(key))
                self.assertLess(steps.index(key), steps.index(restore))
                self.assertLess(steps.index(restore), steps.index(timestamps))
                self.assertLess(steps.index(timestamps), steps.index(build))

    def test_source_time_metadata_binds_the_frozen_prebuild_key_prefix(self):
        for lane, job in self.jobs.items():
            with self.subTest(lane=lane):
                steps = step_sources(job)
                restore = step_with(steps, 'ci-build-cache.py restore --lane ' + lane)
                operation = 'stage' if lane == 'package' else 'snapshot'
                snapshot = step_with(steps, 'ci-build-cache.py ' + operation + ' --lane ' + lane)
                for step in (restore, snapshot):
                    # Xcode may rewrite Package.resolved originHash while
                    # keeping pins unchanged. Cache metadata must retain the
                    # identity computed from the original checkout inputs.
                    self.assertEqual(field_value(step, 'HARC_CI_CACHE_PREFIX', 10),
                                     '${{ steps.' + lane + '_cache_key.outputs.prefix }}')

    def test_failed_or_fork_runs_cannot_prune_or_publish_cache(self):
        for lane, job in self.jobs.items():
            steps = step_sources(job)
            for step in (step_with(steps, 'ci-build-cache.py prune --lane ' + lane),
                         step_with(steps, 'uses: actions/cache/save@')):
                with self.subTest(lane=lane, step=step.splitlines()[0]):
                    condition = field_value(step, 'if')
                    self.assertIsNotNone(condition)
                    self.assertIn('success()', condition)
                    self.assertIn("github.event_name == 'push'", condition)
                    self.assertIn('github.event.pull_request.head.repo.full_name == github.repository',
                                  condition)
                    self.assertNotIn('always()', condition)
                    self.assertNotIn('failure()', condition)
                    self.assertNotIn('cancelled()', condition)
                    for event, same_repository in (('push', True), ('pull_request', True),
                                                   ('pull_request', False)):
                        for successful in (False, True):
                            self.assertEqual(cache_publication_allowed(
                                condition, successful=successful, event=event,
                                same_repository=same_repository,
                            ), successful and (event == 'push' or same_repository),
                                (lane, event, same_repository, successful))

    def test_saves_follow_all_validation_and_cache_pruning(self):
        last_gate = {'package': 'Relay pinned-TLS pairing lifecycle',
                     'macos': 'Verify embedded helpers',
                     'mobile': 'Verify mobile source identity'}
        for lane, job in self.jobs.items():
            with self.subTest(lane=lane):
                steps = step_sources(job)
                prune = step_with(steps, 'ci-build-cache.py prune --lane ' + lane)
                save = step_with(steps, 'uses: actions/cache/save@')
                gate = step_with(steps, '- name: ' + last_gate[lane])
                self.assertLess(steps.index(gate), steps.index(prune))
                self.assertLess(steps.index(prune), steps.index(save))
                self.assertEqual(steps[-1], save)

    def test_cache_hits_never_skip_compilation_runtime_or_execution_gates(self):
        self.assertNotIn('cache-hit', self.workflow)
        required = {
            'package': ('Build package tests', 'Listener cancellation ownership regression',
                        'Blocking I/O executor regression', 'swift test',
                        'Protocol external construction boundaries',
                        'Recording publication across a mounted volume',
                        'Recording publication process interruption',
                        'Recording publication storage failures',
                        'Direct pinned-TLS pairing lifecycle', 'Relay pinned-TLS pairing lifecycle'),
            'macos': ('Build macOS app and tests', 'macOS app and UI regression',
                      'Enforce macOS test execution', 'Verify embedded helpers'),
            'mobile': ('Bounded mobile configuration tests', 'Verify mobile source identity'),
        }
        for lane, names in required.items():
            steps = step_sources(self.jobs[lane])
            for name in names:
                with self.subTest(lane=lane, step=name):
                    step = step_with(steps, '- name: ' + name + '\n')
                    self.assertIsNone(field_value(step, 'if'))
                    self.assertNotIn('continue-on-error: true', step)

    def test_package_stages_reusable_outputs_before_security_fixtures(self):
        job = self.jobs['package']
        self.assertLess(job.index('swift build --build-tests --jobs 2'),
                        job.index('ci-build-cache.py stage --lane package'))
        # Staging also snapshots content-bound source times. Later security
        # fixtures may use disposable module caches and must not replace it.
        self.assertEqual(job.count('ci-build-cache.py stage --lane package'), 1)
        self.assertNotIn('ci-build-cache.py snapshot --lane package', job)
        self.assertLess(job.index('ci-build-cache.py stage --lane package'),
                        job.index('Listener cancellation ownership regression'))

    def test_macos_build_and_execution_use_the_same_explicit_cache_paths_and_head(self):
        steps = step_sources(self.jobs['macos'])
        build = step_with(steps, '- name: Build macOS app and tests')
        execution = step_with(steps, '- name: macOS app and UI regression')
        snapshot = step_with(steps, 'ci-build-cache.py snapshot --lane macos')
        self.assertLess(steps.index(build), steps.index(snapshot))
        self.assertLess(steps.index(snapshot), steps.index(execution))
        for step in (build, execution):
            self.assertIn('-derivedDataPath .ci-cache/macos/DerivedData', step)
            self.assertIn('-clonedSourcePackagesDirPath .ci-cache/macos/SourcePackages', step)
            self.assertIn('HARC_BUILD_SHA="$(git rev-parse HEAD)"', step)

    def test_mobile_runner_has_explicit_lane_owned_paths(self):
        job = self.jobs['mobile']
        self.assertIn('HARC_MOBILE_CONFIGURATION_DERIVED: .ci-cache/mobile/DerivedData', job)
        self.assertIn('HARC_MOBILE_CONFIGURATION_CLONED_PACKAGES: .ci-cache/mobile/SourcePackages',
                      job)

    def test_mobile_snapshot_requires_the_combined_build_and_runtime_stage(self):
        steps = step_sources(self.jobs['mobile'])
        validation = step_with(steps, '- name: Bounded mobile configuration tests')
        identity = step_with(steps, '- name: Verify mobile source identity')
        snapshot = step_with(steps, 'ci-build-cache.py snapshot --lane mobile')
        prune = step_with(steps, 'ci-build-cache.py prune --lane mobile')
        self.assertLess(steps.index(validation), steps.index(identity))
        self.assertLess(steps.index(identity), steps.index(snapshot))
        self.assertLess(steps.index(snapshot), steps.index(prune))
        self.assertIsNone(field_value(snapshot, 'if'))

    def test_built_app_identity_is_verified_against_the_current_commit(self):
        for lane, name, plist in (
            ('macos', 'Verify embedded helpers', '$APP/Contents/Info.plist'),
            ('mobile', 'Verify mobile source identity', '$APP/Info.plist'),
        ):
            with self.subTest(lane=lane):
                step = step_with(step_sources(self.jobs[lane]), '- name: ' + name)
                self.assertIn("PlistBuddy -c 'Print :HarcBuildSHA'", step)
                self.assertIn(plist, step)
                self.assertRegex(step, r'= "\$\(git rev-parse HEAD\)"')
                existence_check = 'test -f "' + plist + '"'
                self.assertIn(existence_check, step)
                self.assertLess(step.index(existence_check), step.index('PlistBuddy'))

    def test_mobile_identity_uses_the_target_product_name(self):
        project = (ROOT / 'project.yml').read_text()
        target = re.search(r'(?ms)^  HarcMobile:\n(.*?)(?=^  [\w-]+:\n|\Z)', project)
        self.assertIsNotNone(target, 'Missing authoritative HarcMobile target')
        product = re.search(r'(?m)^        PRODUCT_NAME:\s*(\S+)\s*$', target.group(1))
        self.assertIsNotNone(product, 'Missing explicit mobile product name')
        product_name = product.group(1).strip('\"\'')
        identity = step_with(step_sources(self.jobs['mobile']),
                             '- name: Verify mobile source identity')
        app = re.search(r'(?m)^APP=(.+)$', field_value(identity, 'run'))
        self.assertIsNotNone(app)
        self.assertEqual(app.group(1),
                         '.ci-cache/mobile/DerivedData/Build/Products/'
                         'Debug-iphonesimulator/' + product_name + '.app')


if __name__ == '__main__':
    unittest.main()
