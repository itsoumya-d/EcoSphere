import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:ecosphare/core/services/mvvm_feature_coordinator.dart';

void main() {
  group('FeatureViewModel (Clean Architecture & MVVM)', () {
    test('test_normal_clean_architecture_use_case_and_mvvm_state: transitions idle -> loading -> ready', () async {
      final observed = <ViewStatus>[];
      var repoCalls = 0;
      final vm = FeatureViewModel<String, String>(
        useCase: (query) async {
          repoCalls++;
          return DomainResult.success('profile:$query');
        },
        nowMs: () => 1700000000000,
      );
      vm.addListener(() => observed.add(vm.state.status));

      expect(vm.state.status, equals(ViewStatus.idle));
      final state = await vm.load(
        'member-42',
        session: AuthSessionContext(userId: 'member-42', expiresAtMs: 1700000060000),
      );

      expect(repoCalls, equals(1));
      expect(state.status, equals(ViewStatus.ready));
      expect(state.data, equals('profile:member-42'));
      expect(state.fromCache, isFalse);
      expect(observed, equals([ViewStatus.loading, ViewStatus.ready]));
    });

    test('test_empty_query_key_rejected_with_clear_error: throws ArgumentError on empty query or userId', () async {
      final vm = FeatureViewModel<String, String>(
        useCase: (q) async => DomainResult.success(q),
      );

      expect(
        () => vm.load(
          '   ',
          session: AuthSessionContext(userId: 'u1', expiresAtMs: 2000),
        ),
        throwsArgumentError,
      );
      expect(
        () => AuthSessionContext(userId: '', expiresAtMs: 2000),
        throwsArgumentError,
      );
    });

    test('test_malformed_policy_or_session_throws_argument_error: rejects non-positive TTL and frame budget', () {
      expect(
        () => FeatureViewModelPolicy(cacheTtlMs: -1, frameBudgetMs: 16),
        throwsArgumentError,
      );
      expect(
        () => FeatureViewModelPolicy(cacheTtlMs: 1000, frameBudgetMs: 0),
        throwsArgumentError,
      );
    });

    test('test_boundary_cache_ttl_and_frame_budget_measurement: exact TTL boundary reuses cache and meets 16ms budget', () async {
      var now = 10000;
      var repoCalls = 0;
      final vm = FeatureViewModel<String, List<int>>(
        policy: FeatureViewModelPolicy(cacheTtlMs: 5000, frameBudgetMs: 16),
        nowMs: () => now,
        useCase: (query) async {
          repoCalls++;
          return DomainResult.success(List<int>.generate(250, (i) => i));
        },
      );

      final sw = Stopwatch()..start();
      final first = await vm.load('journey-1', session: AuthSessionContext(userId: 'u1', expiresAtMs: 99999));
      now = 15000; // exact boundary: 15000 - 10000 == 5000 <= cacheTtlMs
      final cached = await vm.load('journey-1', session: AuthSessionContext(userId: 'u1', expiresAtMs: 99999));
      now = 15001; // 1ms past TTL -> triggers fresh use case
      final refreshed = await vm.load('journey-1', session: AuthSessionContext(userId: 'u1', expiresAtMs: 99999));
      sw.stop();

      expect(first.fromCache, isFalse);
      expect(cached.fromCache, isTrue);
      expect(refreshed.fromCache, isFalse);
      expect(repoCalls, equals(2));
      expect(sw.elapsedMilliseconds, lessThan(16));
      expect(refreshed.renderDurationUs, lessThan(16000));
    });

    test('test_dependency_and_auth_failures_surface_typed_error_state: expired session and repository exception do not throw', () async {
      final vm = FeatureViewModel<String, String>(
        nowMs: () => 5000,
        useCase: (_) async => throw TimeoutException('upstream timeout'),
      );

      final expiredState = await vm.load(
        'claims',
        session: AuthSessionContext(userId: 'u1', expiresAtMs: 4999),
      );
      expect(expiredState.status, equals(ViewStatus.error));
      expect(expiredState.errorCode, equals(DomainFailureCode.unauthorized));

      final timeoutState = await vm.load(
        'claims',
        session: AuthSessionContext(userId: 'u1', expiresAtMs: 6000),
      );
      expect(timeoutState.status, equals(ViewStatus.error));
      expect(timeoutState.errorCode, equals(DomainFailureCode.dependencyFailure));
      expect(timeoutState.errorMessage, contains('upstream timeout'));
    });

    test('test_invariant_single_flight_deduplication_and_dispose_safety: coalesces 4 concurrent loads into 1 and stays silent after dispose', () async {
      var repoCalls = 0;
      final vm = FeatureViewModel<String, String>(
        nowMs: () => 1000,
        useCase: (query) async {
          repoCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          return DomainResult.success('ok:$query');
        },
      );
      final session = AuthSessionContext(userId: 'u1', expiresAtMs: 9999);

      final results = await Future.wait([
        vm.load('summary', session: session),
        vm.load('summary', session: session),
        vm.load('summary', session: session),
        vm.load('summary', session: session),
      ]);

      expect(repoCalls, equals(1));
      for (final r in results) {
        expect(r.status, equals(ViewStatus.ready));
        expect(r.data, equals('ok:summary'));
      }

      var listenerCallsAfterDispose = 0;
      vm.addListener(() => listenerCallsAfterDispose++);
      vm.dispose();
      final cancelled = await vm.load('after-dispose', session: session);
      expect(cancelled.errorCode, equals(DomainFailureCode.cancelled));
      expect(listenerCallsAfterDispose, equals(0));
    });
  });
}
