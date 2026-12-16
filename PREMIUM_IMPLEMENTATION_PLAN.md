# Natlu premium transformation: engineering plan and current status

Baseline: Natlu commit `54fb443deb112ef489013725092eb4d8c7fbf566`. This is an incremental plan, not a claim of completion.

## Baseline and constraints

* The existing Flutter application uses `recite_quran` and sherpa-onnx's quantized Zipformer v3 model for offline Quran-specific recognition. Solo capture delegates to the package; Maglis has its own 16 kHz capture path. Keep these paths and the QVP vector Mushaf intact.
* The app has page following for a **known controller coordinate**, sequential Surah advancement and a separate voice-search flow. That does not establish continuous automatic identification of arbitrary Surah changes while tracking. Do not present it as implemented.
* Native `recite_quran` 1.0.5 extracts the model from bundled assets to the application documents directory and reuses it. Its public `initialize()` takes no model path. Web uses its own model caching. Neither should be described as a verified, version-aware download manager. The model referenced by `pubspec.yaml` is absent from this checkout. The Hugging Face model repository currently responds that access is restricted; a build and redistribution require authorized access and verified terms. Do not invent a public download or checksum.
* No root license file was found in this checkout. The published `recite_quran` 1.0.5 package contains restrictive terms, including free-to-end-user and noncommercial conditions. The model metadata describes its license as `other` but its gated model card cannot be reviewed anonymously. Confirm repository, font, QVP, Quran data, model, and dependency permissions with their rights holders before distribution; do not assume an open-source label grants commercial rights.
* A temporary Flutter SDK was installed for analysis and unit tests; it is not part of the project deliverable. No mobile device, model or recorded test corpus is available. Full builds, microphone, accuracy, performance, offline and device QA remain unverified.

## Implementation sequence

1. Establish reproducible Flutter/toolchain versions and a lockfile; acquire the model with authorization and verify a publisher-provided digest. Obtain a licensed, representative recorded-recitation test corpus. Inventory and test existing features on Android, iOS and web before modifying the ASR pipeline.
2. Build a model lifecycle against a verified model manifest and an engine API that accepts an installed path. On native, stage to persistent application support storage, check available space, stream real progress, support range resume only when the server validates the object, checksum before atomic activation, retain the last valid version, and handle cancellation/retry. For web, explicitly handle browser storage quotas and eviction; IndexedDB is not equivalent to guaranteed permanent storage. Add settings, version and consent UI. Keep native bundled-model compatibility until migration is tested.
3. Integrate Quran-wide candidate search with the live transcription stream without opening a second microphone or resetting the ASR. Require repeated, sufficiently discriminative evidence and a margin over alternate matches; handle ambiguous repeated phrases as uncertain. Serialize and epoch-guard asynchronous candidate results, preload data, preserve incoming audio through retarget, and test forward/backward/cross-Surah jumps. Evaluate latency and false navigation rates on real speech before enabling automatically.
4. Stabilize page-follow navigation under rapid consecutive coordinates; animate adjacent page turns, use an efficient transition for long jumps, respect reduced-motion, and never mutate the recognition anchor simply because a page animation ended. Preserve manual navigation and audio/Maglis behavior.
5. Add a session lifecycle with explicit microphone state, pause/resume/end and safe interruption handling. Store timestamped evidence and confidence separately from definitive verdicts. Expose only classifications supported and validated by the engine; do not label uncertain ASR or pronunciation as a certain mistake.
6. Persist sessions, Ayah coverage and supported word-level events locally with a versioned schema, migrations, bounded storage and privacy controls. Create useful history and review views using actual stored evidence; do not infer completed Ayahs from skipped ranges.
7. Refine the reading shell and controls using restrained translucent surfaces away from Quran text, preserving QVP rendering, Uthmani marks, contrast and accessibility. Support light/dark, reduced motion, screen readers and multiple viewport sizes; profile on real devices.
8. Run the requested real-audio, interrupted-download, corruption, restart, airplane-mode and navigation-with-continuous-microphone matrix. Record measurable accuracy, latency, battery, memory and frame timing; document unsupported cases rather than implying success.

## Initial change

A focused page-navigation race and reduced-motion improvement is made separately in `lib/mushaf/mushaf_view.dart`. It does not implement global recognition or model management. It requires Flutter analysis and device regression tests before release.

## Recording history increment

Settings now exposes local recording intervals with their starting positions and a delete action. These are not a record of verses actually spoken or completed; no audio, transcript, mistake count, or pronunciation judgment is stored. Only the most recent 100 intervals are retained. An unexpected process termination can lose an in-progress interval. The recording flag is set immediately before microphone stream startup by the upstream orchestrator, so a very short entry can result if startup fails. Background interruptions follow the existing lifecycle behavior.

Three history unit tests pass using mocked shared preferences (ordering, retention, malformed data); for these isolated tests only, the absent ONNX asset declaration was temporarily removed and then restored. Static analysis of changed files reported no errors or warnings, only four Flutter SDK deprecation infos for existing material imports. No inference or application build was tested; the required ONNX asset remains missing.
