"""Experimental pause-hint smoke test with a local recitation WAV and pause.

This tests that a hint appears, not that it is correct; a correct Al-Fatiha
recording loop was misinterpreted after it repeated into the next verse.
Do not treat this as accuracy validation.

Start serve.py first. Requires Playwright, Chromium, network access for the first
verified model download, and a WAV file supplied by the tester. No audio ships
with this test. Example: RECITATION_WAV=/tmp/reference.wav python3 ...
Set SIMULATE_INTERRUPT=1 to simulate the microphone track ending.
"""
import os
from playwright.sync_api import sync_playwright

wav = os.environ.get('RECITATION_WAV')
if not wav or not os.path.isfile(wav):
    raise SystemExit('Set RECITATION_WAV to an existing mono test recording.')
args = ['--no-sandbox', '--use-fake-device-for-media-stream',
        '--use-fake-ui-for-media-stream', f'--use-file-for-fake-audio-capture={wav}']
with sync_playwright() as p:
    options = {'headless': True, 'args': args}
    if os.environ.get('CHROMIUM_PATH'):
        options['executable_path'] = os.environ['CHROMIUM_PATH']
    browser = p.chromium.launch(**options)
    page = browser.new_page(viewport={'width': 450, 'height': 850}, service_workers='block')
    errors = []
    page.on('pageerror', lambda error: errors.append(str(error)))
    page.add_init_script('''
      window.__denyMic = true; window.__micCalls = 0; window.__tracks = [];
      const getMedia = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
      navigator.mediaDevices.getUserMedia = async function(constraints) {
        window.__micCalls++;
        if (window.__denyMic) throw new DOMException('Test denial', 'NotAllowedError');
        const stream = await getMedia(constraints);
        window.__tracks.push(...stream.getAudioTracks());
        return stream;
      };
    ''')
    page.add_init_script("localStorage.setItem('flutter.experimental_pause_review', 'true');")
    page.goto(os.environ.get('NATLU_URL', 'http://127.0.0.1:8080/'), wait_until='domcontentloaded')
    page.locator('flt-semantics-placeholder').wait_for(timeout=60000)
    page.locator('flt-semantics-placeholder').evaluate('(e) => e.click()')
    page.get_by_text('Settings', exact=True).wait_for(timeout=60000)
    page.get_by_role('button', name='Start recording').click(force=True)
    page.get_by_text('Download', exact=True).last.click(force=True, timeout=15000)
    page.get_by_text('Microphone could not start. Check permission and device settings, then try again.',
                     exact=True).last.wait_for(timeout=240000)
    assert page.evaluate("localStorage.getItem('flutter.recitation_sessions_v1')") is None
    page.evaluate('window.__denyMic = false')
    page.get_by_role('button', name='Start recording').click(force=True)
    page.wait_for_function('window.__tracks.some(t => t.readyState === "live")', timeout=30000)
    try:
        page.get_by_text('Unclear match at the highlighted word. Try it again; this is not a confirmed mistake.', exact=True).last.wait_for(timeout=35000)
        print('PAUSE HINT SHOWN', flush=True)
    except Exception as error:
        raise AssertionError('No tentative pause hint detected') from error
    if os.environ.get('SIMULATE_INTERRUPT') == '1':
        page.wait_for_timeout(8000)
        # track.stop() alone does not fire ended; dispatch it to simulate device loss.
        page.evaluate('''() => { const track = window.__tracks.find(t => t.readyState === "live");
          track.stop(); track.dispatchEvent(new Event("ended")); }''')
        page.get_by_text('Recording stopped because the microphone was interrupted. Check the device and start again.',
                         exact=True).last.wait_for(timeout=30000)
        page.get_by_role('button', name='Start recording').wait_for(timeout=15000)
    else:
        page.wait_for_timeout(1000)
        page.get_by_role('button', name='Stop recording').click(force=True)
    page.wait_for_function('window.__tracks.length > 0 && window.__tracks.every(t => t.readyState === "ended")', timeout=30000)
    page.wait_for_function("localStorage.getItem('flutter.recitation_sessions_v1') !== null", timeout=15000)
    page.get_by_text('Settings', exact=True).last.click(force=True, timeout=15000)
    page.get_by_text('Recording sessions', exact=True).last.click(force=True, timeout=15000)
    page.get_by_text('Starting position: 1:1', exact=False).last.click(force=True, timeout=15000)
    page.get_by_text('These are tentative tracker observations, not confirmed recitation mistakes.',
                     exact=True).last.wait_for(timeout=15000)
    assert not errors, errors
    print('PASS: denial, audio history, review, track cleanup; simulated interruption:',
          os.environ.get('SIMULATE_INTERRUPT') == '1')
    browser.close()
