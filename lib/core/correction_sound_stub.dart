import 'package:flutter/services.dart';

void primeCorrectionSound() {}
Future<void> playCorrectionSound() => SystemSound.play(SystemSoundType.alert);
