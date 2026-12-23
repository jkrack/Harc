"""Run the production mobile shell flow with synthetic tools; never launch Xcode."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'scripts/test-mobile-configuration.sh'
SETUP_SYNC_SUITE = 'HarcMobileUITests/HarcMobileReleaseReadinessUITests'
REVIEW_SAMPLE = SETUP_SYNC_SUITE + '/testOfflineReviewSampleAndPrivacyAreReachableWithoutHost'
SETUP_SYNC_CASES = (REVIEW_SAMPLE,) + tuple(SETUP_SYNC_SUITE + '/' + name for name in (
    'testSetupAndSyncOpensFromLibraryHostPill',
    'testSendingStatusOpensFromSetupAndSync',
    'testEmptyLocalRecordingsOpenFromSetupAndSync',
    'testRepeatedSetupAndSyncPresentationPreservesSelectedTab',
))
PRIVACY_CASES = tuple('HarcMobileAppTests/HarcMobileReviewSampleTests/' + name for name in (
    'testPrivacyExplainsEncryptedContentAndReusableRelayRoutes',
    'testPrivacyDistinguishesForgettingFromRevokingAccess',
    'testPrivacyPreservesLocalRecordingAndSharingBoundaries',
))
RECORDING_CASES = (
    'HarcMobileAppTests/HarcMobileCapturePipelineTests/testDroppedBufferBeforeCheckpointSurvivesQuotaRecovery',
    'HarcMobileAppTests/HarcMobileCapturePipelineTests/testDroppedBufferMarksFirstPostGapSampleOnNormalStop',
    'HarcMobileAppTests/HarcMobileCapturePipelineTests/testHostTimeGapOnEmptyConversionSurvivesBufferedOutput',
    'HarcMobileAppTests/HarcMobileCapturePipelineTests/testHostTimeGapOnEmptyConversionSurvivesFinalDrain',
    'HarcMobileAppTests/HarcMobileCapturePipelineTests/testQuotaInsideConvertedBufferReportsOnlyDurablePrefix',
    'HarcMobileAppTests/HarcMobileFinalizationRecoveryTests/testRouteRebuildWriterFailureBeforeAndAfterAudioCheckpoint',
)


class MobileStageBudgetTests(unittest.TestCase):
    def invoke(self, scenario='pass', omitted_test=None, configuration_env=None, extra_tests=()):
        with tempfile.TemporaryDirectory(prefix='harc-mobile-budget-') as directory:
            root = Path(directory)
            scripts = root / 'scripts'
            scripts.mkdir()
            for name in ('test-mobile-configuration.sh', 'build-concurrency.sh',
                         'check-xcode-test-results.py'):
                shutil.copy2(ROOT / 'scripts' / name, scripts / name)
            # Simulate guard outcomes, not lifecycle internals (covered by
            # test_run_package_tests.py). Log exact command and budget forwarding.
            (scripts / 'run-package-tests.py').write_text('''import json, os, subprocess, sys
from pathlib import Path
a = sys.argv[1:]
with open('calls.jsonl', 'a') as f: f.write(json.dumps(a) + '\\n')
command = a[a.index('--') + 1:]
if os.environ['SCENARIO'] == 'timeout' and command[-1] == 'test-without-building':
    print('** TEST SUCCEEDED **')  # Text must never override timeout status.
    raise SystemExit(124)
raise SystemExit(subprocess.call(command))
''')
            (scripts / 'select-ios-configuration-simulator.py').write_text(
                "import json,sys\nfrom pathlib import Path\n"
                "Path(sys.argv[1]).write_text(json.dumps({'destination': 'platform=iOS Simulator,id=fixture'}))\n")
            required = re.findall(r'--require-test ([^\s\\]+)', SCRIPT.read_text())
            executed = [key for key in required if key != omitted_test]
            executed.extend(key for key in extra_tests if key not in required and key != omitted_test)
            nodes = []
            for bundle in ('HarcMobileAppTests', 'HarcMobileUITests'):
                nodes.append({'nodeType': 'Test Bundle', 'name': bundle, 'children': [
                    {'nodeType': 'Test Case', 'nodeIdentifier': key.split('/', 1)[1],
                     'result': 'Passed'} for key in executed if key.startswith(bundle + '/')]})
            (root / 'tree.json').write_text(json.dumps({'testNodes': nodes}))
            (root / 'summary.json').write_text(json.dumps({
                'result': 'Passed', 'totalTestCount': len(executed), 'passedTests': len(executed),
                'failedTests': 0, 'skippedTests': 0, 'expectedFailures': 0, 'testFailures': []}))
            bin_path = root / 'bin'
            bin_path.mkdir()
            tools = {
                'uname': "print('arm64')",
                'df': "print('Filesystem 1024-blocks Used Available Capacity Mounted\\nfixture 99999999 0 99999999 0% /')",
                'git': "print('fixture-exact-source')",
                'xcodebuild': '''import json, os, sys
from pathlib import Path
a = sys.argv[1:]
with open('xcode.jsonl', 'a') as f: f.write(json.dumps(a) + '\\n')
scenario = os.environ['SCENARIO']
if a[-1] == 'build-for-testing':
    raise SystemExit(65 if scenario == 'build-failure' else 0)
if scenario == 'test-failure': raise SystemExit(65)
if scenario != 'missing-result':
    p = Path(a[a.index('-resultBundlePath') + 1]); p.mkdir(parents=True)
    (p / 'Info.plist').write_text('synthetic seal')
''',
                'xcrun': '''import os, sys
from pathlib import Path
with open('exports.txt', 'a') as f: f.write(sys.argv[4] + '\\n')
p = Path(sys.argv[sys.argv.index('--path') + 1])
if not (p / 'Info.plist').exists(): raise SystemExit(1)
if os.environ['SCENARIO'] == 'corrupt-result': print('{broken'); raise SystemExit(0)
print(Path('summary.json' if sys.argv[4] == 'summary' else 'tree.json').read_text())
''',
            }
            for name, body in tools.items():
                path = bin_path / name
                path.write_text('#!' + sys.executable + '\n' + body + '\n')
                path.chmod(0o755)
            env = dict(os.environ, PATH=str(bin_path) + os.pathsep + os.environ['PATH'],
                       SCENARIO=scenario, CI='true')
            for key in list(env):
                if key.startswith('HARC_'):
                    env.pop(key)
            env.update(configuration_env or {})
            result = subprocess.run(['bash', str(scripts / SCRIPT.name)], cwd=root,
                                    env=env, capture_output=True, text=True, timeout=20)
            def lines(name):
                p = root / name
                return [json.loads(line) for line in p.read_text().splitlines()] if p.exists() else []
            gate_path = root / '.build/mobile-configuration/configuration-execution-gate.json'
            gate = json.loads(gate_path.read_text()) if gate_path.exists() else None
            return result, lines('calls.jsonl'), lines('xcode.jsonl'), gate, (root / 'exports.txt').exists()

    def test_success_uses_separate_bounded_stages_and_same_products(self):
        result, guards, builds, gate, exported = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(gate['passed'])
        self.assertTrue(exported)
        self.assertEqual([a[a.index('--timeout-seconds') + 1] for a in guards], ['1800', '1500'])
        self.assertEqual([a[a.index('--diagnostics-dir') + 1] for a in guards],
                         ['.build/mobile-configuration/build-diagnostics', '.build/mobile-configuration/diagnostics'])
        self.assertEqual([a[-1] for a in builds], ['build-for-testing', 'test-without-building'])
        test_args = builds[1][:-1]
        i = test_args.index('-resultBundlePath')
        self.assertEqual(test_args[i + 1], '.build/mobile-configuration/configuration.xcresult')
        del test_args[i:i + 2]
        self.assertEqual(builds[0][:-1], test_args)
        self.assertIn('HARC_BUILD_SHA=fixture-exact-source', test_args)
        self.assertEqual(test_args[test_args.index('-jobs') + 1], '2')
        self.assertNotIn('-clonedSourcePackagesDirPath', test_args)

    def test_persistent_cache_paths_are_shared_without_skipping_build_or_tests(self):
        with tempfile.TemporaryDirectory(prefix='harc-mobile-cache-') as directory:
            cache = Path(directory) / 'persistent cache'
            derived = cache / 'DerivedData'
            clones = cache / 'SourcePackages'
            packages = cache / 'packages'
            clones.mkdir(parents=True)
            marker = clones / 'retained-source-marker'
            marker.write_text('retained dependency source')
            environment = {
                'HARC_MOBILE_CONFIGURATION_DERIVED': str(derived),
                'HARC_MOBILE_CONFIGURATION_CLONED_PACKAGES': str(clones),
                'HARC_MOBILE_CONFIGURATION_PACKAGE_CACHE': str(packages),
            }
            for _ in range(2):
                result, guards, builds, gate, exported = self.invoke(configuration_env=environment)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(len(guards), 2)
                self.assertEqual([arguments[-1] for arguments in builds],
                                 ['build-for-testing', 'test-without-building'])
                for arguments in builds:
                    for option, expected in (
                        ('-derivedDataPath', str(derived)),
                        ('-clonedSourcePackagesDirPath', str(clones)),
                        ('-packageCachePath', str(packages)),
                    ):
                        self.assertEqual(arguments.count(option), 1)
                        self.assertEqual(arguments[arguments.index(option) + 1], expected)
                self.assertTrue(exported)
                self.assertTrue(gate['passed'])
                self.assertEqual(marker.read_text(), 'retained dependency source')

    def test_build_failure_never_launches_tests_or_exports_results(self):
        result, guards, builds, gate, exported = self.invoke('build-failure')
        self.assertEqual(result.returncode, 65)
        self.assertEqual(len(guards), 1)
        self.assertEqual(len(builds), 1)
        self.assertIsNone(gate)
        self.assertFalse(exported)

    def test_selected_and_required_tests_exist_in_their_target_sources(self):
        selectors = re.findall(r'(?:-only-testing:|--require-test )([^\s\\]+)', SCRIPT.read_text())
        for selector in selectors:
            with self.subTest(selector=selector):
                parts = selector.split('/')
                self.assertIn(len(parts), (2, 3))
                bundle, suite = parts[:2]
                source_path = ROOT / bundle / (suite + '.swift')
                self.assertTrue(source_path.is_file(), f'{selector}: missing {source_path}')
                source = source_path.read_text()
                self.assertIsNotNone(re.search(r'\b(?:class|struct)\s+' + re.escape(suite) + r'\b', source),
                                     f'{selector}: missing test suite declaration')
                if len(parts) == 3:
                    self.assertIsNotNone(re.search(r'\bfunc\s+' + re.escape(parts[2]) + r'\s*\(', source),
                                         f'{selector}: no matching test method in {source_path}')

    def test_moved_host_and_completion_order_each_require_execution(self):
        suite = 'HarcMobileAppTests/HarcMobileUploadPreparationTests'
        for method in (
            'testLockedMovedHostRecovery',
            'testAttachedWakeWaitsForReconciliation',
            'testForegroundScheduleInvalidatesPausedInventoryAndKeepsACK',
            'testLockedMissingCommitAcceptsLateExactACKBeforeCompletion',
            'testLockedRePairCannotReviveQueuedUpload',
            'testLockedHostFirst401RequiresFreshGrantAndRecordingAction',
            'testLockedTLSRequiresOriginalPinnedHostForTaskAndSession',
            'testLockedPairingChangeDrainsTasksAndFlushesBeforeCommit',
            'testLockedGrantChangeDuringDiscoveryRejectsOldRetryAndLateFailure',
            'testLockedStoragePressureDefersSameRouteAcrossReopen',
            'testLockedInventoryDeadlinePreservesNextWakeAndACK',
            'testRepeatedRequestsCannotExtendFirstWakeOrDropThirdPass',
        ):
            case = suite + '/' + method
            with self.subTest(case=case):
                result, _, builds, gate, _ = self.invoke(omitted_test=case)
                for arguments in builds:
                    self.assertIn('-only-testing:' + suite, arguments)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(gate['errors'], ['required test missing or not passed: ' + case])

    def test_setup_and_privacy_cases_are_selected_and_execution_required(self):
        source = SCRIPT.read_text()
        required = re.findall(r'--require-test ([^\s\\]+)', source)
        result, _, builds, gate, _ = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(gate['passed'])
        for case in SETUP_SYNC_CASES + PRIVACY_CASES:
            with self.subTest(case=case):
                self.assertEqual(required.count(case), 1)
                for arguments in builds:
                    self.assertEqual(arguments.count('-only-testing:' + case), 1)

    def test_missing_setup_or_privacy_case_fails_the_execution_gate(self):
        for case in SETUP_SYNC_CASES + PRIVACY_CASES:
            with self.subTest(case=case):
                result, _, builds, gate, exported = self.invoke(omitted_test=case)
                self.assertEqual(len(builds), 2)
                self.assertTrue(exported)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(gate['passed'])

    def test_each_recording_case_must_pass_even_if_another_method_replaces_it(self):
        # Include all six in the baseline even if a --require-test flag disappears.
        result, _, builds, baseline, _ = self.invoke(extra_tests=RECORDING_CASES)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        other = ('HarcMobileAppTests/HarcMobileFinalizationRecoveryTests/'
                 'testWriterExhaustionStopsEngineBeforeRegistrationAndAllowsImmediateRestart')
        for case in RECORDING_CASES:
            for arguments in builds:
                self.assertIn('-only-testing:' + case.rsplit('/', 1)[0], arguments)
            for replacement in ((), (other,)):
                with self.subTest(case=case, replacement=replacement):
                    result, _, _, gate, _ = self.invoke(
                        omitted_test=case, extra_tests=RECORDING_CASES + replacement)
                    self.assertEqual(gate['testCount'], baseline['testCount'] - 1 + len(replacement))
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual(gate['errors'], ['required test missing or not passed: ' + case])

    def test_test_failure_or_timeout_cannot_become_a_pass(self):
        for scenario, code in [('test-failure', 65), ('timeout', 124)]:
            with self.subTest(scenario=scenario):
                result, guards, _, gate, exported = self.invoke(scenario)
                self.assertEqual(result.returncode, code)
                self.assertEqual(len(guards), 2)
                self.assertIsNone(gate)
                self.assertFalse(exported)

    def test_missing_or_corrupt_result_fails_closed(self):
        for scenario in ('missing-result', 'corrupt-result'):
            with self.subTest(scenario=scenario):
                result, _, _, gate, exported = self.invoke(scenario)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(exported)
                self.assertFalse(gate and gate['passed'])

    def test_timeout_change_preserves_exact_selection_and_gate_requirements(self):
        # Baseline 1dd2ae5 plus the reviewed replacement of four retired Host-tab
        # selectors with the existing Setup & Sync cases. Other selections stay fixed.
        source = SCRIPT.read_text()
        diagnostic = ('HarcMobileUITests/HarcMobileReleaseReadinessUITests/'
                      'testRefreshStatusProbePreservesPredicateAndRedactsLabels')
        detail_suite = 'HarcMobileUITests/HarcMobileRecordingDetailUITests'
        detail_cases = [detail_suite + '/' + name for name in (
            'testLocalDetailPlaybackSectionsAndReopening',
            'testLocalDetailSeekPreservesPausedPlayback',
            'testLocalDetailRemainsUsableAtLargestDynamicType',
            'testStorageWarningSurvivesDoneRecentAndLibrary',
        )]
        detail_suites = [
            'HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests',
            'HarcMobileAppTests/HarcMobileAudioEnvelopeTests',
            'HarcMobileAppTests/HarcMobileAudioSummaryRefreshTests',
            detail_suite,
        ]
        transcription_suite = 'HarcMobileAppTests/HarcMobileLocalTranscriptionTests'
        transcription_cases = [transcription_suite + '/' + name for name in (
            'testPreviewPersistsSeparatelyAndExactRetryReusesIt',
            'testRejectsWrongAudioBindingAndInvalidTimeline',
            'testCaptureSuspendsQueueAndModelFailureLeavesAudioUntouched',
            'testInterruptedWorkCannotPublishPartialResultAndResumesOnce',
            'testMismatchedRequestCannotRelabelAnActiveJob',
            'testBackgroundLaunchDefersInferenceUntilForeground',
            'testRestoreDoesNotStartUnrequestedHistoricalWork',
        )]
        detail_cases.append('HarcMobileAppTests/HarcMobileAudioEnvelopeTests/'
                            'testLongLocalPlaybackSeeksExactlyWhilePaused')
        detail_cases.append(detail_suite + '/testNotesAutosaveAndLibraryPinSurviveRelaunchWithoutMac')
        detail_cases.extend('HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/' + name for name in (
            'testNotesAutosaveBeforeHostAndSurviveRelaunch',
            'testNewerTypingSurvivesQueuedNotesAndRelaunchThenSyncs',
            'testAutosaveKeepsBothVersionsWhenMacNotesChanged',
            'testNotesDoNotAutomaticallyFollowAnotherHostAuthority',
            'testFailedPhoneWriteNeverClaimsSavedAndCanRetry',
            'testNotesAndPinBothSyncAfterLocalRelaunch',
            'testPinWaitsForQueuedNotesRevisionBeforeSending',
            'testPinAcknowledgementKeepsPhoneOverrideUntilLibraryCacheCatchesUp',
            'testSettledPinDoesNotOverwriteLaterMacChange',
            'testLateDetailCannotBindPhoneNotesToAnotherHost',
            'testForeignRecordingDetailCannotPopulatePhoneNotes',
            'testRetainedMetadataCannotRouteToAnotherAuthorityOfSameLibrary',
            'testNotesFilesRejectSymlinkedDirectoryWithoutChangingTarget',
        ))
        detail_cases.append('HarcMobileAppTests/HarcMobileLocalLibraryTests/'
                            'testRemovingPhoneCopyWithoutVerifiedReceiptFailsAndPreservesMaster')
        # Reviewed backlog additions retain the original selection and gate.
        detail_cases.append('HarcMobileAppTests/HarcMobileAudioEnvelopeTests/'
                            'testCanonicalPlaybackPreservesRPCStatusWithoutTransportCause')
        detail_cases.extend('HarcMobileAppTests/HarcMobileLibraryRefreshPresentationTests/' + name
                            for name in ('interruptedFullResyncAndRetry', 'repeatedFullResyncIsBounded'))
        detail_cases.extend('HarcMobileAppTests/HarcMobileUploadPreparationTests/' + name for name in (
            'testLockedRelaunchPersistsVerifiedACKBeforeEveryCompletion',
            'testLockedWakeFailsClosedThenRetriesAndRejectsTampering',
            'testSwipeQuitWaitsForManualLaunchAndKeepsOneRetry',
            'testNewWakeInvalidatesLockedAndUnlockInventories',
            'testQueuedMainDeliveryCannotConsumeTheNextWake',
            'testLockedMovedHostRecovery',
            'testAttachedWakeWaitsForReconciliation',
            'testForegroundScheduleInvalidatesPausedInventoryAndKeepsACK',
            'testLockedMissingCommitAcceptsLateExactACKBeforeCompletion',
            'testLockedRePairCannotReviveQueuedUpload',
            'testLockedHostFirst401RequiresFreshGrantAndRecordingAction',
            'testLockedTLSRequiresOriginalPinnedHostForTaskAndSession',
            'testLockedPairingChangeDrainsTasksAndFlushesBeforeCommit',
            'testLockedGrantChangeDuringDiscoveryRejectsOldRetryAndLateFailure',
            'testLockedStoragePressureDefersSameRouteAcrossReopen',
            'testLockedInventoryDeadlinePreservesNextWakeAndACK',
            'testRepeatedRequestsCannotExtendFirstWakeOrDropThirdPass',
        ))
        detail_cases.extend(RECORDING_CASES)
        protected_cache_suite = 'HarcMobileAppTests/HarcMobileProtectedLibraryCacheTests'
        detail_suites.append(protected_cache_suite)
        detail_cases.extend(protected_cache_suite + '/' + name for name in (
            'lockUnlockNotifications', 'backgroundUnlockStaysClosed', 'lockBeforeCacheCreation',
        ))
        detail_suites.append(transcription_suite)
        detail_cases.extend(transcription_cases)
        detail_cases.append('HarcMobileAppTests/HarcMobileConfigurationTests/'
                            'testEmbeddedRecordingWidgetMatchesAppIdentity')
        first_capture_ui = ('HarcMobileUITests/HarcMobileReleaseReadinessUITests/'
                            'testRecordingGuideLivesInSetupWithoutCrowdingRecordHome')
        home_sync_policy = ('HarcMobileAppTests/HarcMobileCaptureExperienceTests/'
                            'testHomeSyncPresentationCollapsesRoutineStatesWithoutLosingReceiptMeaning')
        for pattern, expected, additions in [
            (r'-only-testing:([^\s\\]+)', '48ef1af92dc02b59bcc98f8c3667545cc01fc80be41f4e43100aa40e130d27a7', detail_suites + [first_capture_ui, REVIEW_SAMPLE]),
            (r'--require-test ([^\s\\]+)', '7ba65537039e397daa9bc5abfeb2c833dc156f59b5e872b9e6095a70502f4714', detail_cases + list(SETUP_SYNC_CASES) + [first_capture_ui, home_sync_policy]),
        ]:
            selected = re.findall(pattern, source)
            reviewed_additions = [diagnostic] + list(PRIVACY_CASES) + additions
            for item in reviewed_additions:
                self.assertEqual(selected.count(item), 1, item)
            # Reviewed additions are required exactly once. All original entries
            # and their order retain the unchanged baseline fingerprint.
            original = [item for item in selected if item not in reviewed_additions]
            self.assertEqual(hashlib.sha256('\n'.join(original).encode()).hexdigest(), expected)


if __name__ == '__main__':
    unittest.main()
