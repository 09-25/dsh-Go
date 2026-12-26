import 'dart:async';

import 'package:flutter/foundation.dart';

/// Coordinates brief UI quiet-downs while the user is actively typing or
/// composing CJK/Pinyin IME text, preventing ambient animations (e.g. pet
/// sprite timers) from contending with IME input frames.
abstract final class TypingFocus {
  static final ValueNotifier<bool> active = ValueNotifier<bool>(false);

  static bool _enabled = true;
  static Timer? _cooldown;

  static bool get enabled => _enabled;

  static void setEnabled(bool value) {
    _enabled = value;
    if (!value) end();
  }

  /// Signals active text input. Holds [active] true until [cooldown] elapses
  /// without another edit.
  static void pulse({bool composing = false}) {
    if (!_enabled) return;
    if (!active.value) active.value = true;
    _cooldown?.cancel();
    _cooldown = Timer(Duration(milliseconds: composing ? 1600 : 1200), () {
      _cooldown = null;
      if (active.value) active.value = false;
    });
  }

  static void end() {
    _cooldown?.cancel();
    _cooldown = null;
    if (active.value) active.value = false;
  }
}
