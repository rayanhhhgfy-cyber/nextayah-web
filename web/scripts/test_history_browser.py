"""Smoke-test history UI against a running local Natlu web build.

Requires Python Playwright and an installed Chromium. Run the local serve.py first;
set CHROMIUM_PATH if Playwright's default Chromium isn't installed. The seeded
session is synthetic and is confined to the test browser's temporary profile.
"""
import json
import os
from playwright.sync_api import sync_playwright

entry = [{"startedAt": "2025-01-01T00:00:00.000Z",
          "endedAt": "2025-01-01T00:01:00.000Z",
          "startSurah": 1, "startAyah": 1, "observedWords": 3,
          "reviewMarkers": [{"surah": 78, "ayah": 1, "wordIndex": 0, "status": 2}],
          "reviewMarkersTruncated": False}]

with sync_playwright() as p:
    options = {"headless": True, "args": ["--no-sandbox"]}
    if os.environ.get("CHROMIUM_PATH"):
        options["executable_path"] = os.environ["CHROMIUM_PATH"]
    browser = p.chromium.launch(**options)
    page = browser.new_page(viewport={"width": 1200, "height": 900}, service_workers="block")
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    # shared_preferences_web stores string values as JSON strings.
    data = json.dumps(json.dumps(json.dumps(entry)))
    page.add_init_script(f"localStorage.setItem('flutter.recitation_sessions_v1', {data});")
    page.goto(os.environ.get("NATLU_URL", "http://127.0.0.1:8080/"), wait_until="domcontentloaded")
    page.locator('flt-semantics-placeholder').wait_for(timeout=60000)
    page.locator('flt-semantics-placeholder').evaluate('(element) => element.click()')
    page.get_by_text('Settings', exact=True).wait_for(timeout=60000)
    def click(text):
        page.get_by_text(text, exact=True).last.click(force=True, timeout=15000)
    click('Settings')
    click('Recording sessions')
    page.get_by_text('2025-01-01  00:00', exact=False).last.click(force=True, timeout=15000)
    page.get_by_text('These are tentative tracker observations, not confirmed recitation mistakes.', exact=True).wait_for(timeout=15000)
    page.get_by_text('Possible pronunciation issue', exact=False).last.click(force=True)
    page.get_by_text('An-Naba’', exact=True).wait_for(timeout=15000)
    page.get_by_text('Quran Mushaf page 582', exact=True).last.wait_for(timeout=15000)
    click('Settings')
    click('Recording sessions')
    click('Delete history')
    click('Delete')
    page.get_by_text('No saved sessions yet', exact=False).last.wait_for(timeout=15000)
    assert page.evaluate("localStorage.getItem('flutter.recitation_sessions_v1')") is None
    print('PASS: synthetic review, revisit to page 582, and confirmed deletion')
    print('Page errors:', errors)
    if errors:
        raise AssertionError(errors)
    browser.close()
