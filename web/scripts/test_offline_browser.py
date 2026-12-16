"""Test one cached-model offline path in Chromium, not full offline coverage.

Serve the release build first. Requires Playwright, a Chromium executable,
network on first load, enough browser storage, and RECITATION_WAV. PROFILE_ROOT
may select a filesystem with enough quota; the temporary browser profile is
removed afterwards. No recording is included or redistributed by this test.
"""
import os
import tempfile
from playwright.sync_api import sync_playwright

wav = os.environ.get('RECITATION_WAV')
if not wav or not os.path.isfile(wav):
    raise SystemExit('Set RECITATION_WAV to an existing mono WAV.')
args = ['--no-sandbox', '--use-fake-device-for-media-stream',
        '--use-fake-ui-for-media-stream', f'--use-file-for-fake-audio-capture={wav}']
with tempfile.TemporaryDirectory(prefix='natlu-offline-', dir=os.environ.get('PROFILE_ROOT')) as profile:
  with sync_playwright() as p:
    options = {'headless': True, 'viewport': {'width': 450, 'height': 850}, 'args': args}
    if os.environ.get('CHROMIUM_PATH'):
        options['executable_path'] = os.environ['CHROMIUM_PATH']
    context = p.chromium.launch_persistent_context(profile, **options)
    page = context.pages[0]
    page_errors = []
    asr_events = []
    offline_model_requests = []
    offline = False
    page.on('pageerror', lambda error: page_errors.append(str(error)))
    page.on('console', lambda msg: asr_events.append(msg.text) if 'ASR Event:' in msg.text else None)
    page.on('request', lambda request: offline_model_requests.append(request.url)
            if offline and '/download-model' in request.url else None)
    page.goto(os.environ.get('NATLU_URL', 'http://127.0.0.1:8080/'), wait_until='domcontentloaded')
    page.locator('flt-semantics-placeholder').evaluate('(e) => e.click()', timeout=60000)
    page.get_by_role('button', name='Start recording').wait_for(timeout=60000)
    page.wait_for_function("navigator.serviceWorker.controller && navigator.serviceWorker.controller.scriptURL.endsWith('/sw.js')", timeout=120000)
    # Explicit test setup: use the real verified publisher model and IndexedDB.
    ok = page.evaluate("async () => !!(await window.fetchSherpaModel('/download-model'))")
    assert ok and page.evaluate('window.isSherpaModelCached()'), 'Model could not be persisted; check browser quota.'
    offline = True
    context.set_offline(True)
    page.reload(wait_until='domcontentloaded', timeout=60000)
    page.locator('flt-semantics-placeholder').evaluate('(e) => e.click()', timeout=60000)
    page.get_by_role('button', name='Start recording').wait_for(timeout=60000)
    assert page.evaluate('window.isSherpaModelCached()')
    page.wait_for_function('window.isOfficialSherpaReady()', timeout=120000)
    # Dispatch the accessibility action directly: persistent headless profiles
    # can route synthetic mouse input to a different CanvasKit semantics layer.
    page.get_by_role('button', name='Start recording').evaluate('(e) => e.click()')
    page.get_by_role('button', name='Stop recording').wait_for(timeout=30000)
    page.wait_for_timeout(9000)
    page.get_by_role('button', name='Stop recording').evaluate('(e) => e.click()')
    page.get_by_role('button', name='Start recording').wait_for(timeout=30000)
    assert asr_events, 'No ASR events observed during offline capture.'
    assert not offline_model_requests, offline_model_requests
    assert not page_errors, page_errors
    print('PASS: cached model, offline reload, fake-mic recording, ASR events and stop; no offline model request')
    context.close()
