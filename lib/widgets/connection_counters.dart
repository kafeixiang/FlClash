import 'package:flutter_riverpod/flutter_riverpod.dart';

mixin ConnectionCountersMixin<T extends ConsumerStatefulWidget>
    on ConsumerState<T> {
  bool get showsConnectionTraffic => true;

  void syncConnectionCounters() {}
}
