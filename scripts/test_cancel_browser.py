"""Test cancellation of a delayed microphone request in an isolated Chromium profile.

Requires Playwright, a running local server, and network access for the initial
verified model download. Set CHROMIUM_PATH to select a browser binary.
"""
import os
from playwright.sync_api import sync_playwright
with sync_playwright() as p:
 b=p.chromium.launch(executable_path=os.environ.get('CHROMIUM_PATH') or None,args=['--no-sandbox','--use-fake-device-for-media-stream','--use-fake-ui-for-media-stream'])
 page=b.new_page(viewport={'width':450,'height':850},service_workers='block'); errors=[];page.on('pageerror',lambda err:errors.append(str(err)))
 page.add_init_script('''window.__calls=0; window.__tracks=[]; const original=navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);navigator.mediaDevices.getUserMedia=async function(c){window.__calls++; await new Promise(resolve => window.__release=resolve); const stream=await original(c);window.__tracks.push(...stream.getAudioTracks()); return stream;};''')
 page.goto(os.environ.get('NATLU_URL','http://127.0.0.1:8080/'),wait_until='domcontentloaded');page.locator('flt-semantics-placeholder').wait_for(timeout=60000);page.locator('flt-semantics-placeholder').evaluate('(e)=>e.click()')
 page.get_by_role('button',name='Start recording').wait_for(timeout=60000);page.get_by_role('button',name='Start recording').click(force=True)
 page.get_by_text('Download',exact=True).last.click(force=True,timeout=15000)
 page.wait_for_function('window.__calls > 0 && !!window.__release',timeout=240000)
 page.get_by_role('button',name='Cancel microphone request').click(force=True,timeout=15000)
 page.get_by_text('Request cancelled. Dismiss any browser permission prompt; access will be closed if it is granted.',exact=True).last.wait_for(timeout=10000)
 page.evaluate('window.__release()')
 page.get_by_role('button',name='Start recording').wait_for(timeout=30000)
 page.wait_for_function('window.__tracks.length > 0 && window.__tracks.every(t=>t.readyState === "ended")',timeout=30000)
 assert page.evaluate('window.__calls') == 1, 'cancelled permission should not open capture stream'
 assert page.evaluate("localStorage.getItem('flutter.recitation_sessions_v1')") is None
 assert not errors,errors
 print('PASS: cancelled pending request, late permission closed, no capture stream or history; errors:',errors)
 b.close()
