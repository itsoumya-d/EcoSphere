import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:ecosphare/core/services/rest_api_client_coordinator.dart';

void main() {
  late RestApiClientCoordinator client;

  setUp(() {
    client = RestApiClientCoordinator(
      initialToken: 'test-jwt-token-12345',
      maxRetries: 2,
      initialRetryDelay: const Duration(milliseconds: 5),
    );
  });

  group('RestApiClientCoordinator', () {
    test(
        'test_normal_request_execution: dispatches authenticated request and parses typed response',
        () async {
      final request = RestApiRequest(
        endpoint: '/api/v1/metrics',
        method: RestHttpMethod.get,
      );

      final response = await client.execute(
        request,
        transport: (req) async {
          expect(req.headers['Authorization'], equals('Bearer test-jwt-token-12345'));
          return const RestApiResponse(
            statusCode: 200,
            data: {'status': 'ok', 'count': 42},
          );
        },
      );

      expect(response.isSuccess, isTrue);
      expect(response.statusCode, equals(200));
      expect(response.data['status'], equals('ok'));
      expect(response.data['count'], equals(42));
    });

    test(
        'test_empty_payload_handling: dispatches request with empty payload producing valid default response',
        () async {
      final request = RestApiRequest(
        endpoint: '/api/v1/ping',
        method: RestHttpMethod.post,
        body: const {},
      );

      final response = await client.execute(
        request,
        transport: (req) async {
          expect(req.body, isEmpty);
          return const RestApiResponse(
            statusCode: 204,
            data: {},
          );
        },
      );

      expect(response.isSuccess, isTrue);
      expect(response.statusCode, equals(204));
      expect(response.data, isEmpty);
    });

    test(
        'test_malformed_endpoint_rejection: throws ArgumentError on malformed or empty endpoint URL',
        () {
      expect(
        () => RestApiRequest(endpoint: ''),
        throwsArgumentError,
      );
      expect(
        () => RestApiRequest(endpoint: 'invalid-url-without-slash'),
        throwsArgumentError,
      );
    });

    test(
        'test_boundary_retry_limit_enforcement: respects exact maximum retry count boundary',
        () async {
      int attempts = 0;
      final request = RestApiRequest(endpoint: '/api/v1/flaky');

      await expectLater(
        client.execute(
          request,
          transport: (req) async {
            attempts++;
            return const RestApiResponse(
              statusCode: 503,
              data: {'error': 'Service Unavailable'},
            );
          },
        ),
        throwsA(isA<ServerFailureException>()),
      );

      // maxRetries = 2 means initial attempt (1) + 2 retries = 3 total attempts
      expect(attempts, equals(3));
    });

    test(
        'test_dependency_timeout_failure: handles simulated network timeout with clear NetworkTimeoutException',
        () async {
      final request = RestApiRequest(
        endpoint: '/api/v1/slow',
        timeout: const Duration(milliseconds: 10),
      );

      await expectLater(
        client.execute(
          request,
          transport: (req) async {
            throw TimeoutException('Simulated network timeout');
          },
        ),
        throwsA(isA<NetworkTimeoutException>()),
      );
    });

    test(
        'test_unauthorized_token_rejection: throws UnauthorizedException on 401 response',
        () async {
      final request = RestApiRequest(endpoint: '/api/v1/secure');

      await expectLater(
        client.execute(
          request,
          transport: (req) async {
            return const RestApiResponse(
              statusCode: 401,
              data: {'error': 'Unauthorized'},
            );
          },
        ),
        throwsA(isA<UnauthorizedException>()),
      );
    });

    test(
        'test_idempotent_deduplication_invariant: concurrent identical requests reuse single inflight dispatch',
        () async {
      int dispatchCount = 0;
      final request = RestApiRequest(
        endpoint: '/api/v1/cached-summary',
        idempotencyKey: 'SUMMARY_20261130',
      );

      final future1 = client.execute(
        request,
        transport: (req) async {
          dispatchCount++;
          await Future.delayed(const Duration(milliseconds: 25));
          return const RestApiResponse(
            statusCode: 200,
            data: {'total': 100},
          );
        },
      );

      final future2 = client.execute(
        request,
        transport: (req) async {
          dispatchCount++;
          return const RestApiResponse(
            statusCode: 200,
            data: {'total': 100},
          );
        },
      );

      final results = await Future.wait([future1, future2]);
      expect(results[0].data['total'], equals(100));
      expect(results[1].data['total'], equals(100));
      expect(dispatchCount, equals(1)); // Deduplicated!
    });
  });
}
