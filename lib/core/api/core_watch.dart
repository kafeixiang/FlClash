part of 'core_client.dart';

final class _Watch<S, E> {
  final CoreClient _client;
  final String _method;
  final Map<String, Object?> _params;
  final Decoder<S>? _decodeSnapshot;
  final E Function(JsonMap event) _decodeEvent;
  final bool Function(E event)? _isLast;
  final bool _resyncOnDrop;
  late final StreamController<WatchFrame<S, E>> _controller;
  int? _requestId;
  int? _sub;
  bool _active = false;
  bool _paused = false;
  bool _resyncing = false;
  int _owed = 0;
  Timer? _reopen;

  _Watch(
    this._client,
    this._method,
    this._params,
    this._decodeSnapshot,
    this._decodeEvent,
    this._isLast,
    this._resyncOnDrop,
  ) {
    _controller = StreamController<WatchFrame<S, E>>(
      sync: true,
      onListen: _start,
      onPause: () => _paused = true,
      onResume: _resume,
      onCancel: _stop,
    );
  }

  Stream<WatchFrame<S, E>> get stream => _controller.stream;

  bool get _bound => _requestId != null || _resyncing;

  void _start() {
    _active = true;
    _client._watches.add(this as _Watch<Object?, Object?>);
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      await _client.ready();
      if (!_active) {
        return;
      }
      final call = _client._begin<_Opened<S>>(
        _method,
        _params,
        _openedDecoder(_decodeSnapshot),
        _defaultTimeout,
      );
      _requestId = call.id;
      final opened = await call.result;
      _opened(call.id, opened);
    } catch (error) {
      _requestId = null;
      fail(error);
    }
  }

  static Decoder<_Opened<T>> _openedDecoder<T>(Decoder<T>? decode) {
    return (result) {
      final body = result as JsonMap;
      final snapshot = decode == null || body['snapshot'] == null
          ? null
          : decode(body['snapshot']);
      return (sub: body['sub'] as int, snapshot: snapshot);
    };
  }

  void _opened(int requestId, _Opened<S> opened) {
    if (!_active || _requestId != requestId) {
      _client._notify(r'$/cancel', {'id': requestId});
      return;
    }
    _sub = opened.sub;
    _client._watchesBySub[opened.sub] = this as _Watch<Object?, Object?>;
    _client._notify(r'$/credit', {'sub': opened.sub, 'n': _initialCredit});
    final resynced = _resyncing;
    _resyncing = false;
    _controller.add(WatchFrame(snapshot: opened.snapshot, resynced: resynced));
  }

  void receive(JsonMap params) {
    if (!_active) {
      return;
    }
    if (params['resync'] == true) {
      _openAgain();
      return;
    }
    final dropped = params['dropped'] as int? ?? 0;
    if (_resyncOnDrop && dropped > 0) {
      _client._notify(r'$/cancel', {'id': _requestId});
      _openAgain();
      return;
    }
    final events = <E>[];
    var last = false;
    for (final item in params['data'] as List? ?? const []) {
      final E event;
      try {
        event = _decodeEvent(item as JsonMap);
      } catch (error) {
        commonPrint.log(
          'Unable to read a $_method event: $error',
          logLevel: LogLevel.error,
        );
        continue;
      }
      events.add(event);
      last = last || (_isLast?.call(event) ?? false);
    }
    _controller.add(WatchFrame(events: events, dropped: dropped));
    if (last) {
      unawaited(_finish());
      return;
    }
    _refill();
  }

  void _openAgain() {
    _detach();
    _resyncing = true;
    _reopen = Timer(_resyncPause, () {
      if (_active) {
        unawaited(_open());
      }
    });
  }

  void _refill() {
    final sub = _sub;
    if (sub == null) {
      return;
    }
    _owed++;
    if (_paused || _owed < _initialCredit ~/ 2) {
      return;
    }
    _client._notify(r'$/credit', {'sub': sub, 'n': _owed});
    _owed = 0;
  }

  void _resume() {
    _paused = false;
    final sub = _sub;
    if (sub != null && _owed > 0) {
      _client._notify(r'$/credit', {'sub': sub, 'n': _owed});
      _owed = 0;
    }
  }

  void _detach() {
    final sub = _sub;
    if (sub != null) {
      _client._watchesBySub.remove(sub);
    }
    _sub = null;
    _requestId = null;
    _owed = 0;
  }

  Future<void> _finish() async {
    await _stop();
    await _controller.close();
  }

  Future<void> _stop() async {
    _active = false;
    _client._watches.remove(this);
    _reopen?.cancel();
    final id = _requestId;
    if (id != null) {
      _client._notify(r'$/cancel', {'id': id});
    }
    _detach();
  }

  void fail(Object error) {
    final wasActive = _active;
    _active = false;
    _client._watches.remove(this);
    _reopen?.cancel();
    _detach();
    if (wasActive && !_controller.isClosed) {
      _controller.addError(error);
      unawaited(_controller.close());
    }
  }
}
