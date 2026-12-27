import 'dart:async';

import 'package:flutter/foundation.dart';

/// Immutable snapshot of the local study focus Pomodoro timer.
@immutable
class StudyFocusState {
  const StudyFocusState({
    this.active = false,
    this.paused = false,
    this.totalSeconds = 25 * 60,
    this.remainingSeconds = 25 * 60,
    this.completedCount = 0,
    this.mutePet = true,
  });

  final bool active;
  final bool paused;
  final int totalSeconds;
  final int remainingSeconds;
  final int completedCount;
  final bool mutePet;

  bool get running => active && !paused;

  double get progress =>
      totalSeconds <= 0 ? 0.0 : (1.0 - (remainingSeconds / totalSeconds)).clamp(0.0, 1.0);

  String get formatted {
    final s = remainingSeconds < 0 ? 0 : remainingSeconds;
    final mins = (s ~/ 60).toString().padLeft(2, '0');
    final secs = (s % 60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  StudyFocusState copyWith({
    bool? active,
    bool? paused,
    int? totalSeconds,
    int? remainingSeconds,
    int? completedCount,
    bool? mutePet,
  }) => StudyFocusState(
    active: active ?? this.active,
    paused: paused ?? this.paused,
    totalSeconds: totalSeconds ?? this.totalSeconds,
    remainingSeconds: remainingSeconds ?? this.remainingSeconds,
    completedCount: completedCount ?? this.completedCount,
    mutePet: mutePet ?? this.mutePet,
  );
}

/// Lightweight local Pomodoro timer tailored for tablet study/coding sessions.
/// When running with [StudyFocusState.mutePet], exposes [petMuted] so ambient
/// pet sprite frames pause automatically without burning GPU/CPU.
abstract final class StudyFocus {
  static const presetsMinutes = <int>[15, 25, 45, 60];

  static final ValueNotifier<StudyFocusState> state = ValueNotifier<StudyFocusState>(const StudyFocusState());

  /// True while a focus session is actively counting down and pet muting is enabled.
  static final ValueNotifier<bool> petMuted = ValueNotifier<bool>(false);

  /// Fires whenever a focus session naturally finishes (value = completedCount).
  static final ValueNotifier<int> completedEvents = ValueNotifier<int>(0);

  static Timer? _timer;

  static void _syncPetMuted() {
    final s = state.value;
    final muted = s.running && s.mutePet;
    if (petMuted.value != muted) petMuted.value = muted;
  }

  static void start(int minutes) {
    final total = (minutes.clamp(1, 180)) * 60;
    _timer?.cancel();
    state.value = state.value.copyWith(
      active: true,
      paused: false,
      totalSeconds: total,
      remainingSeconds: total,
    );
    _syncPetMuted();
    _startTicker();
  }

  static void togglePause() {
    final s = state.value;
    if (!s.active) return;
    if (s.paused) {
      state.value = s.copyWith(paused: false);
      _syncPetMuted();
      _startTicker();
    } else {
      _timer?.cancel();
      _timer = null;
      state.value = s.copyWith(paused: true);
      _syncPetMuted();
    }
  }

  static void stop() {
    _timer?.cancel();
    _timer = null;
    final s = state.value;
    state.value = s.copyWith(
      active: false,
      paused: false,
      remainingSeconds: s.totalSeconds,
    );
    _syncPetMuted();
  }

  static void setMutePet(bool mute) {
    if (state.value.mutePet == mute) return;
    state.value = state.value.copyWith(mutePet: mute);
    _syncPetMuted();
  }

  static void _startTicker() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final s = state.value;
      if (!s.running) {
        _timer?.cancel();
        _timer = null;
        return;
      }
      final next = s.remainingSeconds - 1;
      if (next <= 0) {
        _timer?.cancel();
        _timer = null;
        final done = s.completedCount + 1;
        state.value = s.copyWith(
          active: false,
          paused: false,
          remainingSeconds: s.totalSeconds,
          completedCount: done,
        );
        _syncPetMuted();
        completedEvents.value = done;
      } else {
        state.value = s.copyWith(remainingSeconds: next);
      }
    });
  }
}
