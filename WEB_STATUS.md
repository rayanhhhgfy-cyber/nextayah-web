# Natlu web edition — work in progress

This is not yet the completed recitation product. The Mushaf renders in a Chromium smoke test. Experimental cross-Surah following is available in Settings, but it is off by default and is not yet reliable enough to claim support for arbitrary jumps. Complete mistake classification, polished redesign, broad real-recitation accuracy testing and verified offline operation remain outstanding. The optional web correction sound is a synthesized tentative cue, not a verified mistake; use headphones to avoid feeding it back into the microphone. Browser audio policies may prevent playback.

## Run the compiled web build

Extract the archive, open a terminal in that folder and run:

    python3 serve.py --directory .

Visit http://127.0.0.1:8080. Allow microphone access only when you want to use recitation. The local server forwards model requests only to Natlu's official GitHub release; the browser verifies the exact SHA-256 before loading or caching it. This local helper is not a production web server. Cloudflare deployment requires the supplied Pages function in the source tree. HTTPS is required for microphone access on non-localhost sites.

## Model and testing status

The model is not included in the archive. The browser downloads it from the publisher via the local proxy the first time it is needed. The model checksum and size match the official release metadata. In one Chromium test with service workers disabled, the model was verified and saved in IndexedDB and a subsequent reload reused it without a network model GET. Browsers can evict storage; persistent storage requests are not guarantees. No update management, download resume/cancel controls, storage quota checks or complete offline workflow have been validated. Recorded-audio checks are described below; they do not establish general recognition accuracy or microphone reliability.

Do not redistribute without reviewing upstream software, Quran resource, font and model terms. The package has noncommercial restrictions. The model was obtained from the Natlu public release; the Hugging Face model card is gated, so its full terms have not been reviewed.

## Recorded-audio checks and web matcher fix

Using a temporary EveryAyah Al-Husary recording of 78:1, the web ONNX recognizer emitted phonemes that the existing Quran-wide phonetic search listed among its candidates. The result was ambiguous (four candidates), so it must not be treated as a confident automatic jump. The audio file is not redistributed in this project.

A separate Chromium fake-microphone test with a looped recording of 1:1 exposed an upstream `Uint64List` exception in the JavaScript word matcher. The app now vendors recite_quran 1.0.5 (including its restrictive LICENSE) and uses its existing dynamic-programming matcher on web instead of the unsupported 64-bit Myers implementation. After this change, a repeat of the same fake-microphone session produced ASR and tracker events without that exception. The looped sample also produced questionable red highlights, so this is not evidence of reliable mistake detection or correct tracking. Web-wide phonetic search performance and accuracy remain unverified; a Flutter Chrome regression test timed out in the test harness. A beta cross-Surah follower is now implemented; see below.

For the Mushaf, upstream red word verdicts now use the same tentative warning color as other possible corrections: this avoids presenting an uncalibrated tracker output as a certain mistake. The underlying classifier is unchanged and may still be wrong. Other views and detailed feedback require further review.

## Experimental cross-Surah follow

Enable **Auto-follow Surah (beta)** in Settings. It reuses the existing microphone and Zipformer transcription stream. Search runs locally in a dedicated browser worker. Two consecutive unique search results must agree before a cross-Surah retarget, and ambiguous results do not trigger it. This is a heuristic, not calibrated confidence; false switches are possible. Same-Surah progression remains the existing tracker.

In one headless Chromium test using an EveryAyah Al-Husary recording of An-Naba 78:1 played through a fake microphone while Al-Fatiha was open, the page moved to An-Naba. The test observed one microphone start, no microphone stop, and no ASR reset after the recorded move. Six unit tests also passed. This is a single repeated recording, not evidence of robustness on different voices, mid-Surah starts, jumps, interruptions, noise or pronunciation. Highlighting and skip/repetition judgments remain unvalidated.

## Local session review (work in progress)

New recording sessions can store counts of distinct newly observed tracker word positions and up to 200 tentative flagged positions locally, without storing audio or transcripts. Older entries remain readable. Review shows the corresponding Quran word when available, and a position may be revisited only after recording or voice search stops. These observations are not confirmed mistakes; previously marked positions may not be counted again, so the count is not a reliable measure of coverage or correctness. Retention is limited to 100 sessions; clearing history removes the stored entries.

The history serialization, limits, legacy compatibility and targeted recognition regressions passed eight tests; the changed files passed static analysis, and the release build succeeded. A headless Chromium smoke test using a synthetic saved session opened review, navigated to An-Naba page 582, and confirmed deletion from local storage without page errors. The test is in web/scripts/test_history_browser.py in the source. A separate Chromium fake-microphone test with a real recording also saved and opened a session review (see below). Recording-active navigation guards, full accessibility and cross-browser behavior remain untested. Multi-speaker audio validation, classifier calibration, lifecycle edge cases and the other limitations above remain open.


## Microphone startup and recorded-session smoke test

The vendored web audio processor now propagates permission denial and device-start errors and releases the recorder instead of silently reporting success. Recording state, history and the tracking session begin only after microphone startup succeeds; a user-facing warning is shown on failure. The microphone button has separate start/stop accessibility labels. This is not a complete accessibility audit.

Three unit tests cover denied permission, failed device startup and successful stop/disposal using a mocked platform; five history tests also passed. In headless Chromium, a simulated getUserMedia denial showed the warning and saved no session. In the same test, a temporary Al-Husary recording of 1:1 played through Chromium's fake microphone, produced a local history entry, opened its review, and all observed microphone tracks ended after stop. The microphone button was selected using its accessibility role and labels. The test script is web/scripts/test_recording_browser.py in the source and requires a separately supplied WAV; the audio is not redistributed. This is one controlled sample, not a physical-microphone or accuracy test. Physical device disconnects, recording-active navigation, cross-browser behavior and tab closure during real browser permission prompts remain to be tested.


## Microphone interruption handling

On web, the recorder now requests stop-on-input-route-change and responds to unexpected recorder-stop, stream-end, or stream-error notifications. It invalidates pending live-follow work, ends recording or voice-search state, requests recorder cleanup and shows an interruption warning. A normal user-initiated stop suppresses this warning. If recording was active, the existing local history interval closes. Maglis and native behavior have not been comprehensively tested; the browser-focused solo path is the validated path.

Five audio unit tests and five history tests passed. Headless Chromium tests passed for normal stop and for a simulated device loss (the test explicitly stops a fake microphone track and dispatches an ended event). In the simulated interruption, the UI returned to Start recording, showed the warning, released the observed audio tracks, saved a session and opened review. This simulates a browser event and is not a physical USB unplug, OS permission revocation, or a cross-browser accessibility test. A simulated pending-permission cancellation is now tested; see below.


## Pending microphone cancellation and offline bootstrap

The recording control offers a cancel action while microphone acquisition is pending. If cancelled, it invalidates the request and closes any device that arrives late; the browser permission prompt itself cannot be programmatically dismissed, and the user may need to close it. Two unit tests and a headless Chromium test simulate late permission and device startup; they verify no capture session or history entry after cancellation and that late tracks are released. A real browser permission prompt and voice-search cancellation are not yet end-to-end tested.

The custom service worker now precaches Chromium CanvasKit, the core Quran phoneme data and the Sherpa runtime, and its cache version was bumped. Flutter's generated service worker is disabled for this build to avoid competing workers on the same scope. Rebuild with `--pwa-strategy=none` as well as the other release flags. In one headless Chromium test with sufficient persistent storage, the app reloaded offline, verified and reused its saved model, started a fake microphone, produced ASR events, and stopped without requesting the model again. The initial model was explicitly populated for the test, and the page had been visited online. This does not prove a complete offline workflow: unvisited QVP pages depend on previously saved page data, and audio timing and remote audio requests also failed offline. The reproducible test is `web/scripts/test_offline_browser.py` in the source.

In a storage-constrained Chromium profile, the verified model failed to persist with a quota error. The app now warns that the model is usable only for the current session and may need downloading again; this warning was observed in the browser. Browser storage eviction remains possible even after a successful save. Fifteen targeted unit tests passed, as did browser tests for synthetic history, recorded-audio history, normal stop, simulated interruption, and cancelled pending microphone access. These are not substitutes for real-device, cross-browser, accessibility or recognition-accuracy testing.


## Experimental pause review hints (off by default)

The original sequencer waits for a later matching word before flagging a skipped or mismatched word, so it often leaves the current word unflagged when recitation pauses. The web build now has an opt-in **Pause review hints (experimental)** setting. It uses a simple audio-energy pause heuristic and, only when the matcher still has at least two unmatched recognized characters, marks the current word with a tentative warning. It does not advance or commit the tracker cursor and a later match can clear the hint. Hints are local and may be saved in the session review.

**Important test correction:** the earlier test looped a correct Al-Husary Al-Fatiha 1:1 recording after a short silence; the hint occurred after the verse repeated into the next expected verse, so it did not establish a false hint at the first pause. In revised single-play tests with 30 seconds of appended silence, neither Al-Husary nor Al-Minshawy reciting 1:1 produced a hint while 1:1 was selected. One Al-Husary An-Naba 78:1 sample did produce a hint while 1:1 was selected, but reciting a different passage is not a controlled wrong-word test. The looped test did expose unreliable handling of repeated verses. The feature is therefore disabled by default and must not be presented as reliable mistake detection. Microphone levels, pauses, noise, ASR errors, incomplete words and different reciters can all produce misleading hints or missed errors; thresholds are not calibrated. It does not change or validate pronunciation classification and does not play a mistake sound. Further real-audio testing with documented correct and intentionally incorrect samples is essential.

Nineteen targeted tests passed, including silence-only, pause rearming, non-advancing uncertain events and protocol/history serialization. The single-play test source is `web/scripts/test_pause_single_play.py`; external test audio is not included. These three samples are not a representative accuracy benchmark.

## Offline wording and accessibility update

The model consent and installation text no longer promise guaranteed offline access or a single lifetime download. Cached data can be evicted, and unvisited pages or audio can require a connection. The HTML viewport no longer explicitly disables user zoom; this change is not a full accessibility audit.

### Tentative feedback audit (latest)

The verse-list renderer now uses the warning color for status 3 as well as pause hints, including on the active word. The guide describes highlights as possible matches or review suggestions. The detail sheet labels model output as recognized rather than the user's confirmed pronunciation and explicitly warns that recognition can be wrong. These presentation changes do not improve or validate recognition accuracy, classify repetitions, or establish a reliable mistake verdict. Targeted widget, pause and history tests passed (11 tests); static analysis reported only existing Flutter material deprecation notices; release build succeeded. Browser and real-audio tests were not rerun after this presentation-only change.

### Repetition and pause hints

Pause review now suppresses its optional tentative hint when the entire unconsumed recognized string exactly equals the previous reference word (at least four phonemes) and the current and previous words are not prefixes of one another. This is a conservative ambiguity guard, not a repetition classifier: it neither consumes speech nor advances or rewinds the tracker, and it may suppress a hint for an actual mismatch that resembles the preceding word. Other repetitions, partial or imperfect ASR, and subsequent alignment remain unhandled or unvalidated. Six pause-review unit tests passed, including the new exact-replay and identical-adjacent-word cases; static analysis found no issues in the changed engine/test files; the release build succeeded. The unit tests simulate recognizer stream state, not actual recitations. A browser smoke-test attempt could not start because the Playwright Chromium executable was unavailable in this environment; no new real-audio or browser validation was completed for this change.
