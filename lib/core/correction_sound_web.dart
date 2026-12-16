import 'dart:js_interop';

@JS('natluPrimeCorrectionSound')
external void _prime();
@JS('natluPlayCorrectionSound')
external void _play();

void primeCorrectionSound() {
  try { _prime(); } catch (_) {}
}

Future<void> playCorrectionSound() async {
  try { _play(); } catch (_) {}
}
