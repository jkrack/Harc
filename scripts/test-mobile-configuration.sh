#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test "$(uname -m)" = arm64
df -Pk "$PWD" | awk 'NR == 2 { exit ($4 < 5242880) }'
OUTPUT="${HARC_MOBILE_CONFIGURATION_OUTPUT:-.build/mobile-configuration}"
DERIVED="${HARC_MOBILE_CONFIGURATION_DERIVED:-$OUTPUT/derived}"
source scripts/build-concurrency.sh
harc_configure_build_jobs
XCODE_OPTIONS=(-skipMacroValidation -skipPackagePluginValidation)
if [[ -n "$HARC_BUILD_JOB_COUNT" ]]; then
  XCODE_OPTIONS+=(-jobs "$HARC_BUILD_JOB_COUNT")
fi
if [[ -n "${HARC_MOBILE_CONFIGURATION_PACKAGE_CACHE:-}" ]]; then
  mkdir -p "$HARC_MOBILE_CONFIGURATION_PACKAGE_CACHE"
  XCODE_OPTIONS+=(-packageCachePath "$HARC_MOBILE_CONFIGURATION_PACKAGE_CACHE")
fi
if [[ -n "${HARC_MOBILE_CONFIGURATION_CLONED_PACKAGES:-}" ]]; then
  mkdir -p "$HARC_MOBILE_CONFIGURATION_CLONED_PACKAGES"
  XCODE_OPTIONS+=(-clonedSourcePackagesDirPath "$HARC_MOBILE_CONFIGURATION_CLONED_PACKAGES")
fi
mkdir -p "$OUTPUT"
python3 scripts/select-ios-configuration-simulator.py "$OUTPUT/destination.json"
DESTINATION=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["destination"])' "$OUTPUT/destination.json")
SOURCE_SHA=$(git rev-parse HEAD)
# Build and execute the same selection, destination and products in separate budgets.
# Cold compilation must not consume the time needed to run tests and seal xcresult.
TEST_OPTIONS=("${XCODE_OPTIONS[@]}" \
  -project Harc.xcodeproj -scheme HarcMobile -configuration Debug \
  -destination "$DESTINATION" -derivedDataPath "$DERIVED" \
  -parallel-testing-enabled NO -maximum-concurrent-test-simulator-destinations 1 \
  -only-testing:HarcMobileAppTests/HarcMobileConfigurationTests \
  -only-testing:HarcMobileAppTests/HarcMobileCaptureExperienceTests \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testRecordingGuideLivesInSetupWithoutCrowdingRecordHome \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testOfflineReviewSampleAndPrivacyAreReachableWithoutHost \
  -only-testing:HarcMobileAppTests/HarcMobileReviewSampleTests/testPrivacyExplainsEncryptedContentAndReusableRelayRoutes \
  -only-testing:HarcMobileAppTests/HarcMobileReviewSampleTests/testPrivacyDistinguishesForgettingFromRevokingAccess \
  -only-testing:HarcMobileAppTests/HarcMobileReviewSampleTests/testPrivacyPreservesLocalRecordingAndSharingBoundaries \
  -only-testing:HarcMobileAppTests/HarcMobileCapturePipelineTests \
  -only-testing:HarcMobileAppTests/HarcMobileSyncStatusPresentationTests \
  -only-testing:HarcMobileAppTests/HarcMobileLocalLibraryTests \
  -only-testing:HarcMobileAppTests/HarcMobileLocalTranscriptionTests \
  -only-testing:HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests \
  -only-testing:HarcMobileAppTests/HarcMobileAudioEnvelopeTests \
  -only-testing:HarcMobileAppTests/HarcMobileAudioSummaryRefreshTests \
  -only-testing:HarcMobileUITests/HarcMobileRecordingDetailUITests \
  -only-testing:HarcMobileAppTests/HarcMobileLibraryRefreshPresentationTests \
  -only-testing:HarcMobileAppTests/HarcMobileProtectedLibraryCacheTests \
  -only-testing:HarcMobileAppTests/HarcMobilePlaybackSessionTests \
  -only-testing:HarcMobileAppTests/HarcMobileFinalizationRecoveryTests \
  -only-testing:HarcMobileAppTests/HarcMobileUploadPreparationTests \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testLocalLibraryIsReachableWithoutHost \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testRefreshStatusProbePreservesPredicateAndRedactsLabels \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testSyncDetailsAreDiscoverableWithoutHostOrRecording \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testSetupAndSyncOpensFromLibraryHostPill \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testSendingStatusOpensFromSetupAndSync \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testEmptyLocalRecordingsOpenFromSetupAndSync \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testRepeatedSetupAndSyncPresentationPreservesSelectedTab \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testRecordHomeRemainsFocusedAtLargestTextAndLibraryOwnsTimeline \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testLibraryDaySummaryRemainsReadableAtLargestText \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testLibraryTextActionsHaveAccessibleContrast \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testLongHostNameKeepsRecordAndToolbarsUsable \
  -only-testing:HarcMobileUITests/HarcMobileReleaseReadinessUITests/testSetupMacCardRemainsUsableAtNormalAndLargestText \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO "HARC_BUILD_SHA=$SOURCE_SHA")
python3 scripts/run-package-tests.py --timeout-seconds 1800 --diagnostics-dir "$OUTPUT/build-diagnostics" -- \
  xcodebuild "${TEST_OPTIONS[@]}" build-for-testing
python3 scripts/run-package-tests.py --timeout-seconds 1500 --diagnostics-dir "$OUTPUT/diagnostics" -- \
  xcodebuild "${TEST_OPTIONS[@]}" -resultBundlePath "$OUTPUT/configuration.xcresult" test-without-building

# A successful xcodebuild exit alone does not prove the selected tests ran.
xcrun xcresulttool get test-results summary --path "$OUTPUT/configuration.xcresult" \
  > "$OUTPUT/configuration-summary.json"
xcrun xcresulttool get test-results tests --path "$OUTPUT/configuration.xcresult" \
  > "$OUTPUT/configuration-test-tree.json"
python3 scripts/check-xcode-test-results.py \
  --summary "$OUTPUT/configuration-summary.json" \
  --tests "$OUTPUT/configuration-test-tree.json" \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testLibraryTextActionsHaveAccessibleContrast \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testLongHostNameKeepsRecordAndToolbarsUsable \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testSetupMacCardRemainsUsableAtNormalAndLargestText \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testSetupAndSyncOpensFromLibraryHostPill \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testSendingStatusOpensFromSetupAndSync \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testEmptyLocalRecordingsOpenFromSetupAndSync \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testRepeatedSetupAndSyncPresentationPreservesSelectedTab \
  --require-test HarcMobileAppTests/HarcMobileCaptureExperienceTests/testSetupMacIconInkStaysInsideItsTileAtEveryTextSize \
  --require-test HarcMobileAppTests/HarcMobileCaptureExperienceTests/testTimelineAccessibilityDescribesOnlyVisibleIntervalsInChronologicalOrder \
  --require-test HarcMobileUITests/HarcMobileRecordingDetailUITests/testLocalDetailPlaybackSectionsAndReopening \
  --require-test HarcMobileUITests/HarcMobileRecordingDetailUITests/testLocalDetailSeekPreservesPausedPlayback \
  --require-test HarcMobileAppTests/HarcMobileAudioEnvelopeTests/testLongLocalPlaybackSeeksExactlyWhilePaused \
  --require-test HarcMobileUITests/HarcMobileRecordingDetailUITests/testLocalDetailRemainsUsableAtLargestDynamicType \
  --require-test HarcMobileUITests/HarcMobileRecordingDetailUITests/testStorageWarningSurvivesDoneRecentAndLibrary \
  --require-test HarcMobileUITests/HarcMobileRecordingDetailUITests/testNotesAutosaveAndLibraryPinSurviveRelaunchWithoutMac \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testNotesAutosaveBeforeHostAndSurviveRelaunch \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testNewerTypingSurvivesQueuedNotesAndRelaunchThenSyncs \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testAutosaveKeepsBothVersionsWhenMacNotesChanged \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testNotesDoNotAutomaticallyFollowAnotherHostAuthority \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testFailedPhoneWriteNeverClaimsSavedAndCanRetry \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testNotesAndPinBothSyncAfterLocalRelaunch \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testPinWaitsForQueuedNotesRevisionBeforeSending \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testPinAcknowledgementKeepsPhoneOverrideUntilLibraryCacheCatchesUp \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testSettledPinDoesNotOverwriteLaterMacChange \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testLateDetailCannotBindPhoneNotesToAnotherHost \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testForeignRecordingDetailCannotPopulatePhoneNotes \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testRetainedMetadataCannotRouteToAnotherAuthorityOfSameLibrary \
  --require-test HarcMobileAppTests/HarcMobileRecordingDetailPresentationTests/testNotesFilesRejectSymlinkedDirectoryWithoutChangingTarget \
  --require-test HarcMobileAppTests/HarcMobileLocalLibraryTests/testRemovingPhoneCopyWithoutVerifiedReceiptFailsAndPreservesMaster \
  --require-test HarcMobileAppTests/HarcMobileLocalTranscriptionTests/testPreviewPersistsSeparatelyAndExactRetryReusesIt \
  --require-test HarcMobileAppTests/HarcMobileLocalTranscriptionTests/testRejectsWrongAudioBindingAndInvalidTimeline \
  --require-test HarcMobileAppTests/HarcMobileLocalTranscriptionTests/testCaptureSuspendsQueueAndModelFailureLeavesAudioUntouched \
  --require-test HarcMobileAppTests/HarcMobileLocalTranscriptionTests/testInterruptedWorkCannotPublishPartialResultAndResumesOnce \
  --require-test HarcMobileAppTests/HarcMobileLocalTranscriptionTests/testMismatchedRequestCannotRelabelAnActiveJob \
  --require-test HarcMobileAppTests/HarcMobileLocalTranscriptionTests/testBackgroundLaunchDefersInferenceUntilForeground \
  --require-test HarcMobileAppTests/HarcMobileLocalTranscriptionTests/testRestoreDoesNotStartUnrequestedHistoricalWork \
  --require-test HarcMobileAppTests/HarcMobileLibraryRefreshPresentationTests/interruptedFullResyncAndRetry \
  --require-test HarcMobileAppTests/HarcMobileLibraryRefreshPresentationTests/repeatedFullResyncIsBounded \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedRelaunchPersistsVerifiedACKBeforeEveryCompletion \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedWakeFailsClosedThenRetriesAndRejectsTampering \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testSwipeQuitWaitsForManualLaunchAndKeepsOneRetry \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testNewWakeInvalidatesLockedAndUnlockInventories \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testQueuedMainDeliveryCannotConsumeTheNextWake \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedMovedHostRecovery \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testAttachedWakeWaitsForReconciliation \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testForegroundScheduleInvalidatesPausedInventoryAndKeepsACK \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedMissingCommitAcceptsLateExactACKBeforeCompletion \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedRePairCannotReviveQueuedUpload \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedHostFirst401RequiresFreshGrantAndRecordingAction \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedTLSRequiresOriginalPinnedHostForTaskAndSession \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedPairingChangeDrainsTasksAndFlushesBeforeCommit \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedGrantChangeDuringDiscoveryRejectsOldRetryAndLateFailure \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedStoragePressureDefersSameRouteAcrossReopen \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testLockedInventoryDeadlinePreservesNextWakeAndACK \
  --require-test HarcMobileAppTests/HarcMobileUploadPreparationTests/testRepeatedRequestsCannotExtendFirstWakeOrDropThirdPass \
  --require-test HarcMobileAppTests/HarcMobileProtectedLibraryCacheTests/lockUnlockNotifications \
  --require-test HarcMobileAppTests/HarcMobileProtectedLibraryCacheTests/backgroundUnlockStaysClosed \
  --require-test HarcMobileAppTests/HarcMobileProtectedLibraryCacheTests/lockBeforeCacheCreation \
  --require-test HarcMobileAppTests/HarcMobileAudioEnvelopeTests/testCanonicalPlaybackPreservesRPCStatusWithoutTransportCause \
  --require-bundle HarcMobileAppTests \
  --require-test HarcMobileAppTests/HarcMobileConfigurationTests/testEmbeddedRecordingWidgetMatchesAppIdentity \
  --require-test HarcMobileAppTests/HarcMobileCaptureExperienceTests/testHomeSyncPresentationCollapsesRoutineStatesWithoutLosingReceiptMeaning \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testRecordingGuideLivesInSetupWithoutCrowdingRecordHome \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testOfflineReviewSampleAndPrivacyAreReachableWithoutHost \
  --require-test HarcMobileAppTests/HarcMobileReviewSampleTests/testPrivacyExplainsEncryptedContentAndReusableRelayRoutes \
  --require-test HarcMobileAppTests/HarcMobileReviewSampleTests/testPrivacyDistinguishesForgettingFromRevokingAccess \
  --require-test HarcMobileAppTests/HarcMobileReviewSampleTests/testPrivacyPreservesLocalRecordingAndSharingBoundaries \
  --require-bundle HarcMobileUITests \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testRefreshStatusProbePreservesPredicateAndRedactsLabels \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testRecordHomeRemainsFocusedAtLargestTextAndLibraryOwnsTimeline \
  --require-test HarcMobileUITests/HarcMobileReleaseReadinessUITests/testLibraryDaySummaryRemainsReadableAtLargestText \
  --require-test HarcMobileAppTests/HarcMobileCapturePipelineTests/testDequeuedReconfigurationCheckpointFailureReleasesEveryCaller \
  --require-test HarcMobileAppTests/HarcMobileCapturePipelineTests/testCancelledReconfigurationCheckpointFailureReleasesEveryCaller \
  --require-test HarcMobileAppTests/HarcMobileCapturePipelineTests/testReconfigurationAfterWriterFailureFailsInsteadOfWaiting \
  --require-test HarcMobileAppTests/HarcMobileCapturePipelineTests/testFormatChangingRouteRebuildsConverterWithoutSplittingMaster \
  --require-test HarcMobileAppTests/HarcMobileCapturePipelineTests/testDroppedBufferBeforeCheckpointSurvivesQuotaRecovery \
  --require-test HarcMobileAppTests/HarcMobileCapturePipelineTests/testDroppedBufferMarksFirstPostGapSampleOnNormalStop \
  --require-test HarcMobileAppTests/HarcMobileCapturePipelineTests/testHostTimeGapOnEmptyConversionSurvivesBufferedOutput \
  --require-test HarcMobileAppTests/HarcMobileCapturePipelineTests/testHostTimeGapOnEmptyConversionSurvivesFinalDrain \
  --require-test HarcMobileAppTests/HarcMobileCapturePipelineTests/testQuotaInsideConvertedBufferReportsOnlyDurablePrefix \
  --require-test HarcMobileAppTests/HarcMobileFinalizationRecoveryTests/testRouteRebuildWriterFailureBeforeAndAfterAudioCheckpoint \
  --output "$OUTPUT/configuration-execution-gate.json"
