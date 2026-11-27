import 'dart:async';

import 'package:clock/clock.dart' show clock;
import 'package:fl_clash/enum/enum.dart';

const _trafficLapse = Duration(milliseconds: 1500);
const _closestBeats = Duration(milliseconds: 500);

int nextRunTimeMillis(int? shown, Duration elapsed) {
  final rounded = (elapsed.inMilliseconds / 1000).round() * 1000;
  if (shown == null) {
    return rounded;
  }
  final next = shown + 1000;
  return (next - elapsed.inMilliseconds).abs() > 1000 ? rounded : next;
}

class SetupRuntimeTicker {
  SetupRuntimeTicker({
    required this.onFeedChanged,
    required this.readRunTime,
    required this.writeRunTime,
  });

  final void Function(TrafficFeed feed) onFeedChanged;
  final int? Function() readRunTime;
  final void Function(int? value) writeRunTime;

  Timer? _timer;
  DateTime? startTime;
  DateTime? _movedAt;

  void setRunning(bool running, {required TrafficFeed Function() feed}) {
    stop();
    if (!running) {
      startTime = null;
      onFeedChanged(TrafficFeed.off);
      updateRunTime();
      return;
    }
    startTime ??= clock.now();
    updateRunTime();
    sync(feed());
  }

  void sync(TrafficFeed feed) {
    onFeedChanged(feed);
    if (feed != TrafficFeed.everySecond) {
      stop();
      return;
    }
    if (_timer != null) {
      return;
    }
    _tickOnItsOwn();
  }

  void _tickOnItsOwn() {
    updateRunTime();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => updateRunTime());
  }

  void tickWithTraffic() {
    final timer = _timer;
    if (timer == null) {
      return;
    }
    timer.cancel();
    updateRunTime();
    _timer = Timer(_trafficLapse, _tickOnItsOwn);
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  void updateRunTime() {
    final started = startTime;
    if (started == null) {
      _movedAt = null;
      writeRunTime(null);
      return;
    }
    final now = clock.now();
    final movedAt = _movedAt;
    // A sample landing just after the ticker's own beat is the same second.
    if (movedAt != null && now.difference(movedAt) < _closestBeats) {
      return;
    }
    _movedAt = now;
    writeRunTime(nextRunTimeMillis(readRunTime(), now.difference(started)));
  }
}
