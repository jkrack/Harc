# Apple Speech qualification

Harc's Apple Speech candidate must be evaluated as a private, on-device engine,
not only as a successful compile. The qualification records transcript accuracy,
final-phrase coverage, word-timing validity, latency, repeat stability, and memory
for both ordinary per-request analysis and the opt-in retained-model path.

## Run

Use an explicit, consented corpus manifest. The repository's synthetic generator
is safe for a functional diagnostic and reads no user recordings:

```sh
scripts/quality/make-synthetic-stt-corpus.py .context/apple-stt-corpus
scripts/quality/qualify-apple-speech.sh \
  .context/apple-stt-corpus/corpus.json
```

The runner requires 6 GiB free, builds with two Swift workers, runs the exact
Apple engine in a fresh test process, and defaults to three repetitions. It emits
separate unretained and retained result JSON, command logs, `/usr/bin/time`
output, and one-second RSS samples under `.context/apple-speech-qualification/`.
The adjusted peak adds the test processes to growth above the pre-run baseline
of Apple's speech services. Keep the raw columns: those services can be shared
with macOS, so neither the raw total nor the baseline-adjusted number should be
presented as Harc's exact private footprint.

The active Xcode installation must include its Metal Toolchain because Harc's
package graph contains MLX-backed targets even though this gate exercises Apple
Speech. If Xcode reports that component missing, install it before running the
gate; the script does not mutate the developer toolchain automatically.

## Release interpretation

- Every case and repetition must meet its frozen WER ceiling, retain its expected
  final phrase, and return ordered in-range word timing.
- Compare first-case and later-case real-time factors between unretained and
  retained runs. A retained-model claim requires lower repeat start latency on
  the target Mac, not merely a `modelWarm` status bit.
- Review RSS curves for a plateau. A process exit or explicit release is a
  lifecycle result; a bounded test alone is not long-session leak evidence.
- A synthetic corpus is functional evidence only. Release qualification needs a
  consented, representative meeting/dictation corpus with frozen hashes and WER
  ceilings, plus installed-app cold/warm dictation and long-recording checks.
- Do not use canonical recordings or a user's Library implicitly. Qualification
  audio must be explicitly supplied, and all evidence remains local.
