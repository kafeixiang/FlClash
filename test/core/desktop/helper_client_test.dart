import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/core/desktop/helper_client.dart';
import 'package:fl_clash/core/desktop/launcher.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const _sessionId = '0123456789abcdef0123456789abcdef';
const _coreSha256 =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

void main() {
  test('reads the port from the key the Windows service publishes it in', () {
    final peer = File('services/helper/src/service/peer.rs').readAsStringSync();

    expect(peer, contains('const PORT_KEY: &str = r"$helperPortKey";'));
    expect(peer, contains('const PORT_VALUE: &str = "$helperPortValue";'));
  });

  test(
    'start returns a Helper lease identity with matching session and PID',
    () async {
      final adapter = _ResponseAdapter((options) {
        expect(options.path, endsWith('/start'));
        expect(options.data, {
          'address': r'\\.\pipe\FlClashCore_abc',
          'sessionId': _sessionId,
        });
        return _jsonResponse({'sessionId': _sessionId, 'pid': 6456});
      });
      final client = _client(adapter);

      final response = await client.start(
        address: r'\\.\pipe\FlClashCore_abc',
        sessionId: _sessionId,
      );

      expect(response.pid, 6456);
      expect(response.sessionId, _sessionId);
    },
  );

  test('start waits longer than a ping for the Helper to answer', () async {
    Duration? receiveTimeout;
    final client = _client(
      _ResponseAdapter((options) {
        receiveTimeout = options.receiveTimeout;
        return _jsonResponse({'sessionId': _sessionId, 'pid': 6456});
      }),
    );

    await client.start(address: 'test-address', sessionId: _sessionId);

    expect(receiveTimeout, HelperClient.startTimeout);
    expect(receiveTimeout, greaterThan(const Duration(seconds: 2)));
  });

  test('start surfaces the OS error the Helper attaches', () async {
    final client = _client(
      _ResponseAdapter(
        (_) => _jsonResponse({
          'code': 'processLaunchFailed',
          'message': 'spawn failed (os error 577)',
          'details': {'osError': 577},
        }, statusCode: 500),
      ),
    );

    await expectLater(
      client.start(address: 'test-address', sessionId: _sessionId),
      throwsA(
        isA<HelperException>()
            .having((error) => error.code, 'code', 'processLaunchFailed')
            .having((error) => error.details, 'details', {'osError': 577}),
      ),
    );
  });

  test('start rejects a response for another session', () async {
    final client = _client(
      _ResponseAdapter(
        (_) => _jsonResponse({
          'sessionId': 'fedcba9876543210fedcba9876543210',
          'pid': 6456,
        }),
      ),
    );

    await expectLater(
      client.start(address: 'test-address', sessionId: _sessionId),
      throwsA(
        isA<HelperException>().having(
          (error) => error.code,
          'code',
          'invalidResponse',
        ),
      ),
    );
  });

  test('stop waits out the Helper exit budget before giving up', () async {
    Duration? connectTimeout;
    Duration? receiveTimeout;
    final client = _client(
      _ResponseAdapter((options) {
        connectTimeout = options.connectTimeout;
        receiveTimeout = options.receiveTimeout;
        return _jsonResponse({'sessionId': _sessionId, 'stopped': true});
      }),
    );

    await client.stop(_sessionId);

    expect(connectTimeout, HelperClient.stopConnectTimeout);
    expect(connectTimeout, greaterThan(const Duration(seconds: 3)));
    expect(receiveTimeout, HelperClient.stopTimeout);
    expect(receiveTimeout, greaterThan(const Duration(milliseconds: 4500)));
  });

  test('matching stop parses a confirmed response', () async {
    final adapter = _ResponseAdapter((options) {
      expect(options.path, endsWith('/stop'));
      expect(options.data, {'sessionId': _sessionId});
      return _jsonResponse({'sessionId': _sessionId, 'stopped': true});
    });
    final client = _client(adapter);

    final response = await client.stop(_sessionId);

    expect(response.sessionId, _sessionId);
    expect(response.stopped, isTrue);
    expect(response.reason, isNull);
  });

  test('stop rejects an unknown unconfirmed reason', () async {
    final client = _client(
      _ResponseAdapter(
        (_) => _jsonResponse({
          'sessionId': _sessionId,
          'stopped': false,
          'reason': 'unknown',
        }),
      ),
    );

    await expectLater(
      client.stop(_sessionId),
      throwsA(
        isA<HelperException>().having(
          (error) => error.code,
          'code',
          'invalidResponse',
        ),
      ),
    );
  });

  test('session mismatch is typed and never reported as stopped', () async {
    final client = _client(
      _ResponseAdapter(
        (_) => _jsonResponse({
          'sessionId': _sessionId,
          'stopped': false,
          'reason': 'sessionMismatch',
        }, statusCode: 409),
      ),
    );

    await expectLater(
      client.stop(_sessionId),
      throwsA(
        isA<HelperException>()
            .having((error) => error.code, 'code', 'sessionMismatch')
            .having((error) => error.details, 'details', isNull)
            .having(
              (error) => error.toString(),
              'toString',
              isNot(contains(_sessionId)),
            ),
      ),
    );
  });

  test('Helper lease stops only its immutable session', () async {
    final requestedSessions = <Object?>[];
    final client = _client(
      _ResponseAdapter((options) {
        if (options.path.endsWith('/start')) {
          return _jsonResponse({'sessionId': _sessionId, 'pid': 6456});
        }
        requestedSessions.add(options.data);
        return _jsonResponse({
          'sessionId': _sessionId,
          'stopped': false,
          'reason': 'notRunning',
        });
      }),
    );
    final launcher = HelperLauncher(client);
    final lease = await launcher.start(
      sessionId: _sessionId,
      address: 'test-address',
    );

    final result = await lease.stop(const Duration(seconds: 1));

    expect(lease.owner, CoreProcessOwner.helper);
    expect(lease.pid, 6456);
    expect(requestedSessions, [
      {'sessionId': _sessionId},
    ]);
    expect(result.stopped, isFalse);
    expect(result.exitConfirmed, isTrue);
  });

  test('Helper lease retries stop after a transport failure', () async {
    var stopRequests = 0;
    final client = _client(
      _ResponseAdapter((options) {
        if (options.path.endsWith('/start')) {
          return _jsonResponse({'sessionId': _sessionId, 'pid': 6456});
        }
        stopRequests++;
        if (stopRequests == 1) {
          throw DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
          );
        }
        return _jsonResponse({
          'sessionId': _sessionId,
          'stopped': false,
          'reason': 'notRunning',
        });
      }),
    );
    final launcher = HelperLauncher(client, livenessProbe: (_) async => true);
    final lease = await launcher.start(
      sessionId: _sessionId,
      address: 'test-address',
    );

    await expectLater(
      lease.stop(const Duration(seconds: 1)),
      throwsA(
        isA<HelperException>().having(
          (error) => error.code,
          'code',
          'transportError',
        ),
      ),
    );
    final result = await lease.stop(const Duration(seconds: 1));

    expect(stopRequests, 2);
    expect(result.stopped, isFalse);
    expect(result.exitConfirmed, isTrue);
  });

  test(
    'Helper lease confirms the exit of a Core whose Helper is gone',
    () async {
      var stopRequests = 0;
      final probedPids = <int>[];
      final client = _client(
        _ResponseAdapter((options) {
          if (options.path.endsWith('/start')) {
            return _jsonResponse({'sessionId': _sessionId, 'pid': 6456});
          }
          stopRequests++;
          throw DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
          );
        }),
      );
      final launcher = HelperLauncher(
        client,
        livenessProbe: (pid) async {
          probedPids.add(pid);
          return false;
        },
      );
      final lease = await launcher.start(
        sessionId: _sessionId,
        address: 'test-address',
      );

      final result = await lease.stop(const Duration(seconds: 1));
      final repeated = await lease.stop(const Duration(seconds: 1));

      expect(probedPids, [6456]);
      expect(stopRequests, 1);
      expect(result.stopped, isFalse);
      expect(result.exitConfirmed, isTrue);
      expect(repeated, result);
    },
  );

  test(
    'Helper lease keeps owning a live Core when only the Helper is gone',
    () async {
      final client = _client(
        _ResponseAdapter((options) {
          if (options.path.endsWith('/start')) {
            return _jsonResponse({'sessionId': _sessionId, 'pid': 6456});
          }
          return _jsonResponse({
            'code': 'coreStopFailed',
            'message': 'Helper could not stop the Core',
          }, statusCode: HttpStatus.conflict);
        }),
      );
      final launcher = HelperLauncher(
        client,
        livenessProbe: (_) async => false,
      );
      final lease = await launcher.start(
        sessionId: _sessionId,
        address: 'test-address',
      );

      await expectLater(
        lease.stop(const Duration(seconds: 1)),
        throwsA(
          isA<HelperException>().having(
            (error) => error.code,
            'code',
            'coreStopFailed',
          ),
        ),
      );
    },
  );

  test(
    'Helper launcher compensates an uncertain start with exact stop',
    () async {
      final truncatedHeader = DioException(
        requestOptions: RequestOptions(path: '/start'),
        type: DioExceptionType.connectionError,
        error: const HttpException(
          'Connection closed before full header was received',
        ),
      );
      for (final startFailure in [
        (RequestOptions options) => DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
        ),
        (RequestOptions options) =>
            truncatedHeader.copyWith(requestOptions: options),
      ]) {
        final requests = <RequestOptions>[];
        final client = _client(
          _ResponseAdapter((options) {
            requests.add(options);
            if (options.path.endsWith('/start')) {
              throw startFailure(options);
            }
            return _jsonResponse({
              'sessionId': _sessionId,
              'stopped': false,
              'reason': 'notRunning',
            });
          }),
        );
        final launcher = HelperLauncher(client);

        await expectLater(
          launcher.start(sessionId: _sessionId, address: 'test-address'),
          throwsA(
            isA<HelperException>()
                .having((error) => error.code, 'code', 'transportError')
                .having(
                  (error) => error.transport,
                  'transport',
                  HelperTransportOutcome.uncertain,
                ),
          ),
        );

        expect(requests.map((request) => request.path), [
          endsWith('/start'),
          endsWith('/stop'),
        ]);
        expect(requests.last.data, {'sessionId': _sessionId});
      }
    },
  );

  test(
    'Helper launcher skips stop when start never reached the Helper',
    () async {
      final cases =
          <(DioException Function(RequestOptions), HelperTransportOutcome)>[
            (
              (options) => DioException(
                requestOptions: options,
                type: DioExceptionType.connectionTimeout,
              ),
              HelperTransportOutcome.notSent,
            ),
            (
              (options) => DioException(
                requestOptions: options,
                type: DioExceptionType.connectionError,
                error: const SocketException('Network unreachable'),
              ),
              HelperTransportOutcome.notSent,
            ),
            for (final refusedCode in _connectionRefusedErrnos())
              (
                (options) => DioException(
                  requestOptions: options,
                  type: DioExceptionType.connectionError,
                  error: SocketException(
                    'Connection refused',
                    osError: OSError('Connection refused', refusedCode),
                  ),
                ),
                HelperTransportOutcome.refused,
              ),
          ];
      for (final (buildError, expectedOutcome) in cases) {
        final requests = <RequestOptions>[];
        final client = _client(
          _ResponseAdapter((options) {
            requests.add(options);
            throw buildError(options);
          }),
        );
        final launcher = HelperLauncher(client);

        await expectLater(
          launcher.start(sessionId: _sessionId, address: 'test-address'),
          throwsA(
            isA<HelperException>()
                .having((error) => error.code, 'code', 'transportError')
                .having(
                  (error) => error.transport,
                  'transport',
                  expectedOutcome,
                ),
          ),
        );

        expect(requests.map((request) => request.path), [endsWith('/start')]);
      }
    },
  );

  test(
    'real IOHttpClientAdapter separates ECONNREFUSED from truncated response headers',
    () async {
      final closedServer = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final closedPort = closedServer.port;
      await closedServer.close();
      final refusedClient = HelperClient(
        baseUrl: 'http://127.0.0.1:$closedPort',
        expectedHelperPath: () => r'C:\Helper.exe',
        readCoreSha256: () async => _coreSha256,
      );
      await expectLater(
        refusedClient.stop(_sessionId),
        throwsA(
          isA<HelperException>().having(
            (error) => error.transport,
            'transport',
            HelperTransportOutcome.refused,
          ),
        ),
      );

      final truncatingServer = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(truncatingServer.close);
      unawaited(
        truncatingServer.first.then((socket) async {
          await socket.first;
          socket.destroy();
        }),
      );
      final truncatedClient = HelperClient(
        baseUrl: 'http://127.0.0.1:${truncatingServer.port}',
        expectedHelperPath: () => r'C:\Helper.exe',
        readCoreSha256: () async => _coreSha256,
      );
      await expectLater(
        truncatedClient.start(address: 'test-address', sessionId: _sessionId),
        throwsA(
          isA<HelperException>().having(
            (error) => error.transport,
            'transport',
            HelperTransportOutcome.uncertain,
          ),
        ),
      );
    },
  );

  test(
    'Helper launcher skips stop on coreStartInProgress and startCancelled',
    () async {
      for (final code in ['coreStartInProgress', 'startCancelled']) {
        final requests = <RequestOptions>[];
        final client = _client(
          _ResponseAdapter((options) {
            requests.add(options);
            return _jsonResponse({
              'code': code,
              'message': 'conflict',
            }, statusCode: HttpStatus.conflict);
          }),
        );
        final launcher = HelperLauncher(client);

        await expectLater(
          launcher.start(sessionId: _sessionId, address: 'test-address'),
          throwsA(
            isA<HelperException>().having((error) => error.code, 'code', code),
          ),
        );

        expect(requests.map((request) => request.path), [endsWith('/start')]);
      }
    },
  );

  test(
    'concurrent Helper start with the same session does not stop the winner',
    () async {
      final winnerGate = Completer<void>();
      var startRequests = 0;
      var stopRequests = 0;
      final dio = Dio()
        ..httpClientAdapter = _AsyncResponseAdapter((options) async {
          if (options.path.endsWith('/stop')) {
            stopRequests++;
            return _jsonResponse({'sessionId': _sessionId, 'stopped': true});
          }
          startRequests++;
          if (startRequests == 1) {
            await winnerGate.future;
            return _jsonResponse({'sessionId': _sessionId, 'pid': 6456});
          }
          return _jsonResponse({
            'code': 'coreStartInProgress',
            'message': 'another Core start is already in progress',
          }, statusCode: HttpStatus.conflict);
        });
      final client = HelperClient(
        dio: dio,
        baseUrl: 'http://127.0.0.1:47890',
        expectedHelperPath: () => r'C:\Helper.exe',
        readCoreSha256: () async => _coreSha256,
      );
      final launcher = HelperLauncher(client);

      final first = launcher.start(
        sessionId: _sessionId,
        address: 'test-address',
      );
      await pumpEventQueue();
      await expectLater(
        launcher.start(sessionId: _sessionId, address: 'test-address'),
        throwsA(
          isA<HelperException>().having(
            (error) => error.code,
            'code',
            'coreStartInProgress',
          ),
        ),
      );
      expect(stopRequests, 0);

      winnerGate.complete();
      final lease = await first;
      expect(lease.pid, 6456);
      expect(stopRequests, 0);
    },
  );

  test('Helper launcher skips leftover only when compensation stop is actively '
      'refused', () async {
    for (final stopFailure in [
      (RequestOptions options) => _jsonResponse({
        'code': 'coreStopFailed',
        'message': 'Core start is in progress; cancellation requested',
      }, statusCode: HttpStatus.internalServerError),
      (RequestOptions options) => throw DioException(
        requestOptions: options,
        type: DioExceptionType.connectionTimeout,
      ),
    ]) {
      final client = _client(
        _ResponseAdapter((options) {
          if (options.path.endsWith('/start')) {
            throw DioException(
              requestOptions: options,
              type: DioExceptionType.receiveTimeout,
            );
          }
          return stopFailure(options);
        }),
      );
      await expectLater(
        HelperLauncher(
          client,
        ).start(sessionId: _sessionId, address: 'test-address'),
        throwsA(
          isA<UnconfirmedCoreLaunchException>()
              .having((e) => e.leftover.sessionId, 'sessionId', _sessionId)
              .having((e) => e.leftover.pid, 'pid', isNull),
        ),
      );
    }

    for (final refusedCode in _connectionRefusedErrnos()) {
      final refusedClient = _client(
        _ResponseAdapter((options) {
          if (options.path.endsWith('/start')) {
            throw DioException(
              requestOptions: options,
              type: DioExceptionType.receiveTimeout,
            );
          }
          throw DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
            error: SocketException(
              'Connection refused',
              osError: OSError('Connection refused', refusedCode),
            ),
          );
        }),
      );
      await expectLater(
        HelperLauncher(
          refusedClient,
        ).start(sessionId: _sessionId, address: 'test-address'),
        throwsA(
          isA<HelperException>().having(
            (error) => error.code,
            'code',
            'transportError',
          ),
        ),
      );
    }
  });

  test('ping requires protocol 6 and the expected Helper path', () async {
    final adapter = _ResponseAdapter((options) {
      expect(options.queryParameters, {'coreSha256': _coreSha256});
      return ResponseBody.fromString(
        r'C:\Program Files\FlClash\FlClashHelperService.exe',
        200,
        headers: {
          helperProtocolVersionHeader: [helperProtocolVersion],
          Headers.contentTypeHeader: ['text/plain'],
        },
      );
    });
    final client = _client(
      adapter,
      expectedHelperPath: () =>
          r'C:\Program Files\FlClash\FlClashHelperService.exe',
    );

    expect(await client.readiness(), HelperReadiness.ready);
  });

  test('connection refusal reports a not-ready Helper', () async {
    final client = _client(
      _ResponseAdapter(
        (options) => throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
        ),
      ),
    );

    expect(await client.readiness(), HelperReadiness.notReady);
  });

  test('ping rejects a Helper with the wrong protocol', () async {
    final client = _client(
      _ResponseAdapter(
        (_) => ResponseBody.fromString(
          r'C:\Helper.exe',
          HttpStatus.ok,
          headers: {
            helperProtocolVersionHeader: ['5'],
            Headers.contentTypeHeader: ['text/plain'],
          },
        ),
      ),
    );

    expect(await client.readiness(), HelperReadiness.notReady);
  });

  test('ping rejects a Helper at the wrong path', () async {
    final client = _client(
      _ResponseAdapter(
        (_) => ResponseBody.fromString(
          r'C:\OtherHelper.exe',
          HttpStatus.ok,
          headers: {
            helperProtocolVersionHeader: [helperProtocolVersion],
            Headers.contentTypeHeader: ['text/plain'],
          },
        ),
      ),
    );

    expect(await client.readiness(), HelperReadiness.notReady);
  });

  test(
    'ping rejects a Helper built for another Core without hashing',
    () async {
      final client = _client(
        _ResponseAdapter(
          (_) => _jsonResponse({
            'code': 'coreSha256Mismatch',
            'message': 'Core SHA256 mismatch',
          }, statusCode: HttpStatus.conflict),
        ),
      );

      expect(await client.readiness(), HelperReadiness.notReady);
    },
  );

  test(
    'ping reports a not-ready Helper when the Core is inaccessible',
    () async {
      final client = _client(
        _ResponseAdapter(
          (_) => ResponseBody.fromString(
            'Core executable not found',
            HttpStatus.conflict,
            headers: {
              helperProtocolVersionHeader: [helperProtocolVersion],
              Headers.contentTypeHeader: ['text/plain'],
            },
          ),
        ),
      );

      expect(await client.readiness(), HelperReadiness.notReady);
    },
  );

  test(
    'ping reports notReady for a conflict with an unknown protocol',
    () async {
      final client = _client(
        _ResponseAdapter(
          (_) => ResponseBody.fromString(
            'unrecognized conflict body',
            HttpStatus.conflict,
            headers: {
              helperProtocolVersionHeader: ['5'],
              Headers.contentTypeHeader: ['text/plain'],
            },
          ),
        ),
      );

      expect(await client.readiness(), HelperReadiness.notReady);
    },
  );

  test('missing manifest never probes the Helper', () async {
    final adapter = _ResponseAdapter(
      (_) => throw StateError('ping should not be sent'),
    );
    final client = _client(adapter, readCoreSha256: () async => '');

    expect(await client.readiness(), HelperReadiness.manifestMissing);
    expect(adapter.requestCount, 0);
  });

  test('a manifest read that never returns ends each probe at its deadline, '
      'and the probes share that one read', () async {
    var reads = 0;
    final adapter = _ResponseAdapter(
      (_) => throw StateError('ping should not be sent'),
    );
    final client = _client(
      adapter,
      readCoreSha256: () {
        reads++;
        return Completer<String>().future;
      },
    );
    const deadline = Duration(milliseconds: 50);

    final stopwatch = Stopwatch()..start();
    expect(
      await client.readiness(timeout: deadline, logFailure: false),
      HelperReadiness.notReady,
    );
    expect(
      await client.readiness(timeout: deadline, logFailure: false),
      HelperReadiness.notReady,
    );
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    expect(reads, 1);
    expect(adapter.requestCount, 0);
  });

  group('a manifest read that ends after its probe gave up', () {
    late List<Completer<String>> reads;
    late HelperClient client;
    const deadline = Duration(milliseconds: 50);

    setUp(() {
      reads = [];
      client = _client(
        _ResponseAdapter(
          (_) => ResponseBody.fromString(
            r'C:\Helper.exe',
            HttpStatus.ok,
            headers: {
              helperProtocolVersionHeader: [helperProtocolVersion],
              Headers.contentTypeHeader: ['text/plain'],
            },
          ),
        ),
        readCoreSha256: () => (reads..add(Completer<String>())).last.future,
      );
    });

    test('keeps the SHA it read for the next probe', () async {
      expect(
        await client.readiness(timeout: deadline, logFailure: false),
        HelperReadiness.notReady,
      );
      reads.single.complete(_coreSha256);
      await pumpEventQueue();

      expect(await client.readiness(), HelperReadiness.ready);
      expect(reads, hasLength(1));
    });

    test('is read again by the next probe when it fails', () async {
      expect(
        await client.readiness(timeout: deadline, logFailure: false),
        HelperReadiness.notReady,
      );
      reads.single.completeError(const FileSystemException('locked'));
      await pumpEventQueue();

      final next = client.readiness();
      await pumpEventQueue();
      expect(reads, hasLength(2));
      reads.last.complete(_coreSha256);
      expect(await next, HelperReadiness.ready);
    });
  });

  test('the bundled manifest SHA is read only once across probes', () async {
    var reads = 0;
    final client = _client(
      _ResponseAdapter(
        (_) => ResponseBody.fromString(
          r'C:\Helper.exe',
          HttpStatus.ok,
          headers: {
            helperProtocolVersionHeader: [helperProtocolVersion],
            Headers.contentTypeHeader: ['text/plain'],
          },
        ),
      ),
      readCoreSha256: () async {
        reads++;
        return _coreSha256;
      },
    );

    expect(await client.readiness(), HelperReadiness.ready);
    expect(await client.readiness(), HelperReadiness.ready);
    expect(reads, 1);
  });

  test('an unreadable manifest is retried on the next probe', () async {
    var reads = 0;
    final client = _client(
      _ResponseAdapter(
        (_) => ResponseBody.fromString(
          r'C:\Helper.exe',
          HttpStatus.ok,
          headers: {
            helperProtocolVersionHeader: [helperProtocolVersion],
            Headers.contentTypeHeader: ['text/plain'],
          },
        ),
      ),
      readCoreSha256: () async {
        reads++;
        return reads == 1 ? '' : _coreSha256;
      },
    );

    expect(await client.readiness(), HelperReadiness.manifestMissing);
    expect(await client.readiness(), HelperReadiness.ready);
    expect(reads, 2);
  });

  test('a throwing manifest read reports a missing manifest', () async {
    final adapter = _ResponseAdapter(
      (_) => throw StateError('ping should not be sent'),
    );
    final client = _client(
      adapter,
      readCoreSha256: () async => throw const FileSystemException('locked'),
    );

    expect(await client.readiness(), HelperReadiness.manifestMissing);
    expect(adapter.requestCount, 0);
  });

  test('an HTTP Helper response reports notReady', () async {
    final client = _client(
      _ResponseAdapter(
        (_) => ResponseBody.fromString('broken helper', HttpStatus.badGateway),
      ),
    );

    expect(await client.readiness(), HelperReadiness.notReady);
  });

  test('invalid session IDs are rejected before the request', () async {
    final adapter = _ResponseAdapter(
      (_) => _jsonResponse({'sessionId': _sessionId, 'pid': 1}),
    );
    final client = _client(adapter);

    await expectLater(
      client.start(address: 'test-address', sessionId: 'ABCDEF'),
      throwsA(isA<HelperException>()),
    );
    expect(adapter.requestCount, 0);
  });

  test('launcher resolver uses Helper only while it is ready', () async {
    final direct = FakeLauncher(owner: CoreProcessOwner.direct, pid: 1);
    final helper = FakeLauncher(owner: CoreProcessOwner.helper, pid: 2);
    var helperReadiness = HelperReadiness.ready;
    final resolver = HelperLauncherResolver(
      hasHelper: true,
      directLauncher: direct,
      helperLauncher: helper,
      helperReady: () async => helperReadiness,
      awaitHelper: () => fail('a launch without TUN must not wait'),
    );

    final resolved = await resolver.resolve(helperDemand: null);
    expect(resolved, isA<FallbackCoreLauncher>());
    final fallback = resolved as FallbackCoreLauncher;
    expect(fallback.primary, same(helper));
    expect(fallback.fallback, same(direct));
    helperReadiness = HelperReadiness.notReady;
    expect(await resolver.resolve(helperDemand: null), same(direct));
    helperReadiness = HelperReadiness.manifestMissing;
    expect(await resolver.resolve(helperDemand: null), same(direct));
  });

  test('launcher resolver never probes Helper without one installed', () async {
    final direct = FakeLauncher(owner: CoreProcessOwner.direct, pid: 1);
    final helper = FakeLauncher(owner: CoreProcessOwner.helper, pid: 2);
    var readyCalls = 0;
    final resolver = HelperLauncherResolver(
      hasHelper: false,
      directLauncher: direct,
      helperLauncher: helper,
      helperReady: () async {
        readyCalls++;
        return HelperReadiness.ready;
      },
      awaitHelper: () async {
        readyCalls++;
        return true;
      },
    );

    expect(await resolver.resolve(helperDemand: Object()), same(direct));
    expect(readyCalls, 0);
  });

  test('a launch that needs the Helper waits for it to come up', () async {
    final direct = FakeLauncher(owner: CoreProcessOwner.direct, pid: 1);
    final helper = FakeLauncher(owner: CoreProcessOwner.helper, pid: 2);
    final comesUp = Completer<bool>();
    final resolver = HelperLauncherResolver(
      hasHelper: true,
      directLauncher: direct,
      helperLauncher: helper,
      helperReady: () async => HelperReadiness.notReady,
      awaitHelper: () => comesUp.future,
    );

    var resolved = false;
    final resolving = resolver
        .resolve(helperDemand: Object())
        .whenComplete(() => resolved = true);
    await pumpEventQueue();
    expect(resolved, isFalse, reason: 'a Helper still starting is waited for');
    comesUp.complete(true);

    expect(((await resolving) as FallbackCoreLauncher).primary, same(helper));
  });

  group('FallbackCoreLauncher', () {
    test('returns the Helper lease when the Helper starts the Core', () async {
      final helper = FakeLauncher(owner: CoreProcessOwner.helper, pid: 2);
      final direct = FakeLauncher(owner: CoreProcessOwner.direct, pid: 3);
      final launcher = FallbackCoreLauncher(primary: helper, fallback: direct);

      final lease = await launcher.start(
        sessionId: _sessionId,
        address: 'test-address',
      );

      expect(lease, same(helper.lease));
      expect(helper.startCount, 1);
      expect(direct.startCount, 0);
    });

    test(
      'falls back to the direct Core when the Helper cannot verify the Core',
      () async {
        final helper = FakeLauncher(owner: CoreProcessOwner.helper, pid: 2)
          ..startError = const HelperException(
            code: 'coreVerificationFailed',
            message: 'Core executable SHA256 mismatch',
          );
        final direct = FakeLauncher(owner: CoreProcessOwner.direct, pid: 3);
        final launcher = FallbackCoreLauncher(
          primary: helper,
          fallback: direct,
        );

        final lease = await launcher.start(
          sessionId: _sessionId,
          address: 'test-address',
        );

        expect(lease, same(direct.lease));
        expect(lease.owner, CoreProcessOwner.direct);
        expect(helper.startCount, 1);
        expect(direct.startCount, 1);
      },
    );

    test(
      'falls back to the direct Core when the Helper fails to spawn the Core',
      () async {
        final helper = FakeLauncher(owner: CoreProcessOwner.helper, pid: 2)
          ..startError = const HelperException(
            code: 'processLaunchFailed',
            message: 'unable to spawn the Core',
          );
        final direct = FakeLauncher(owner: CoreProcessOwner.direct, pid: 3);
        final launcher = FallbackCoreLauncher(
          primary: helper,
          fallback: direct,
        );

        final lease = await launcher.start(
          sessionId: _sessionId,
          address: 'test-address',
        );

        expect(lease, same(direct.lease));
        expect(lease.owner, CoreProcessOwner.direct);
        expect(helper.startCount, 1);
        expect(direct.startCount, 1);
      },
    );

    test('does not fall back for ambiguous Helper start failures', () async {
      final helper = FakeLauncher(owner: CoreProcessOwner.helper, pid: 2)
        ..startError = const HelperException(
          code: 'transportError',
          message: 'Helper start request failed',
        );
      final direct = FakeLauncher(owner: CoreProcessOwner.direct, pid: 3);
      final launcher = FallbackCoreLauncher(primary: helper, fallback: direct);

      await expectLater(
        launcher.start(sessionId: _sessionId, address: 'test-address'),
        throwsA(isA<HelperException>()),
      );
      expect(helper.startCount, 1);
      expect(direct.startCount, 0);
    });
  });
}

HelperClient _client(
  _ResponseAdapter adapter, {
  String Function()? expectedHelperPath,
  Future<String> Function()? readCoreSha256,
}) {
  final dio = Dio()..httpClientAdapter = adapter;
  return HelperClient(
    dio: dio,
    baseUrl: 'http://127.0.0.1:47890',
    expectedHelperPath: expectedHelperPath ?? () => r'C:\Helper.exe',
    readCoreSha256: readCoreSha256 ?? () async => _coreSha256,
  );
}

ResponseBody _jsonResponse(Map<String, Object?> body, {int statusCode = 200}) {
  return ResponseBody.fromString(
    jsonEncode(body),
    statusCode,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );
}

final class _ResponseAdapter implements HttpClientAdapter {
  final ResponseBody Function(RequestOptions options) response;
  int requestCount = 0;

  _ResponseAdapter(this.response);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestCount++;
    return response(options);
  }

  @override
  void close({bool force = false}) {}
}

final class _AsyncResponseAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) response;

  _AsyncResponseAdapter(this.response);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => response(options);

  @override
  void close({bool force = false}) {}
}

List<int> _connectionRefusedErrnos() {
  return Platform.isWindows
      ? const [10061, 1225]
      : Platform.isMacOS
      ? const [61]
      : const [111];
}
