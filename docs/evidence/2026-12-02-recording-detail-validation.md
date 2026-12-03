# Recording detail validation, December 2, 2026

This is development evidence for the Transcript, Summary, and My Notes change. It does not qualify a release or live capture.

## Local evidence

The final Mac app and test targets compiled with Xcode's macOS 27 SDK on macOS 26.6.2, using two workers and SSD-backed build output. Builds used an automatic 5 GiB free-space floor and finite stage budgets. The execution-gate checker tests (23) and CI job-partition tests (10) passed.

Both new notes cases passed on an earlier revision: section navigation and relaunch retained notes, and two recordings retained distinct notes when switched with drafts still unsaved. The existing playback, large-transcript switching, and special-character editing cases each also passed in local attempts. Light and dark notes screenshots and a full-summary screenshot were retained.

There was no clean final six-case run. Earlier attempts included activation failures, a large-transcript selection failure, and one missing dollar sign during synthesized typing. The strict transcript equality assertion remained unchanged. A later run passed that typing case; its initial failure is not claimed fixed.

The final native-editor retention change and Undo-through-sections check require hosted UI validation. Earlier passes do not qualify those later changes.

## Desktop input incident

During the last shared-desktop attempt, the Markdown typing sequence reached the owner's active chat and submitted fragments as messages. The run was interrupted, the diagnostic input runners were stopped, and process inspection confirmed none remained. The diagnostic app was closed separately from production Harc. Local input-synthesizing tests must not be retried in this shared session.

Fixture roots and diagnostic bundle IDs isolate application data, not keyboard focus. AGENTS.md now directs input-synthesizing suites to hosted CI or an explicitly reserved isolated desktop.

## Diagnostic artifact limits

One sampled launch stopped in dyld while opening a dependency, before app code ran. Retrying from internal temporary storage alone did not eliminate the stall. A private diagnostic copy also had absolute SSD library search paths removed and was re-signed ad hoc. File-backed compiled sections, including their bytes and addresses, matched the original build before and after that adjustment. Those diagnostic changes were not made to release assets or committed application code and do not establish the launch failure's root cause.

Original failed/interrupted xcresults, logs, source inventories, section hashes, and screenshots remain in the external SSD diagnostics directory. Further qualification belongs to the hosted execution gate, which now requires both notes cases and the Undo-through-sections case.
