import 'package:flutter/foundation.dart';

/// Lifecycle status of a Clean Architecture MVVM feature state.
enum ViewStatus {
  idle,
  loading,
  ready,
  error,
}

/// Typed domain failures surfaced cleanly to presentation layers.
enum DomainFailureCode {
  invalidInput,
  unauthorized,
  dependencyFailure,
  cancelled,
}

/// Result envelope returned by a domain use case without leaking exceptions.
class DomainResult<T> {
  final T? value;
  final DomainFailureCode? errorCode;
  final String? errorMessage;

  const DomainResult._({
    this.value,
    this.errorCode,
    this.errorMessage,
  });

  bool get isSuccess => errorCode == null;

  factory DomainResult.success(T value) => DomainResult._(value: value);

  factory DomainResult.failure(
    DomainFailureCode code,
    String message,
  ) {
    if (message.trim().isEmpty) {
      throw ArgumentError('Failure message cannot be empty');
    }
    return DomainResult._(errorCode: code, errorMessage: message);
  }
}

/// Authenticated caller context checked before executing protected use cases.
class AuthSessionContext {
  final String userId;
  final int expiresAtMs;

  AuthSessionContext({
    required this.userId,
    required this.expiresAtMs,
  }) {
    if (userId.trim().isEmpty) {
      throw ArgumentError('userId cannot be empty');
    }
    if (expiresAtMs <= 0) {
      throw ArgumentError('expiresAtMs must be positive, got: $expiresAtMs');
    }
  }
}

/// Policy configuring TTL caching, frame budget, and auth enforcement.
class FeatureViewModelPolicy {
  final int cacheTtlMs;
  final int frameBudgetMs;
  final bool requireAuth;

  FeatureViewModelPolicy({
    this.cacheTtlMs = 30000,
    this.frameBudgetMs = 16,
    this.requireAuth = true,
  }) {
    if (cacheTtlMs <= 0) {
      throw ArgumentError('cacheTtlMs must be positive, got: $cacheTtlMs');
    }
    if (frameBudgetMs <= 0) {
      throw ArgumentError('frameBudgetMs must be positive, got: $frameBudgetMs');
    }
  }
}

/// Immutable UI state emitted by [FeatureViewModel] for MVVM presentation binding.
class FeatureUiState<T> {
  final ViewStatus status;
  final T? data;
  final DomainFailureCode? errorCode;
  final String? errorMessage;
  final bool fromCache;
  final int renderDurationUs;

  const FeatureUiState({
    required this.status,
    this.data,
    this.errorCode,
    this.errorMessage,
    this.fromCache = false,
    this.renderDurationUs = 0,
  });

  factory FeatureUiState.idle() => const FeatureUiState(status: ViewStatus.idle);
}

class _CacheEntry<T> {
  final T data;
  final int cachedAtMs;

  const _CacheEntry(this.data, this.cachedAtMs);
}

/// MVVM ViewModel coordinating Clean Architecture use cases with single-flight dedup and TTL cache.
class FeatureViewModel<Q, T> extends ChangeNotifier {
  final Future<DomainResult<T>> Function(Q query) useCase;
  final FeatureViewModelPolicy policy;
  final int Function() nowMs;

  FeatureUiState<T> _state = FeatureUiState<T>.idle();
  final Map<String, _CacheEntry<T>> _cache = {};
  final Map<String, Future<FeatureUiState<T>>> _inFlight = {};
  bool _disposed = false;

  FeatureViewModel({
    required this.useCase,
    FeatureViewModelPolicy? policy,
    int Function()? nowMs,
  })  : policy = policy ?? FeatureViewModelPolicy(),
        nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  FeatureUiState<T> get state => _state;

  void _emit(FeatureUiState<T> next) {
    if (_disposed) return;
    _state = next;
    notifyListeners();
  }

  /// Executes [useCase] for [query] with auth verification, cache lookup, and single-flight coalescing.
  Future<FeatureUiState<T>> load(
    Q query, {
    AuthSessionContext? session,
    String Function(Q query)? cacheKeyBuilder,
  }) {
    final key = (cacheKeyBuilder?.call(query) ?? query.toString()).trim();
    if (key.isEmpty) {
      throw ArgumentError('Query cache key cannot be empty');
    }
    if (_disposed) {
      return Future.value(
        FeatureUiState<T>(
          status: ViewStatus.error,
          errorCode: DomainFailureCode.cancelled,
          errorMessage: 'ViewModel disposed before load completed',
        ),
      );
    }

    final currentMs = nowMs();
    if (policy.requireAuth && (session == null || currentMs > session.expiresAtMs)) {
      final authError = FeatureUiState<T>(
        status: ViewStatus.error,
        errorCode: DomainFailureCode.unauthorized,
        errorMessage: 'Session missing or expired; sign in required',
      );
      _emit(authError);
      return Future.value(authError);
    }

    final cached = _cache[key];
    if (cached != null && (currentMs - cached.cachedAtMs) <= policy.cacheTtlMs) {
      final warm = FeatureUiState<T>(
        status: ViewStatus.ready,
        data: cached.data,
        fromCache: true,
        renderDurationUs: 1,
      );
      _emit(warm);
      return Future.value(warm);
    }

    final active = _inFlight[key];
    if (active != null) {
      return active;
    }

    _emit(const FeatureUiState(status: ViewStatus.loading));
    final future = _executeUseCase(query, key, currentMs);
    _inFlight[key] = future;
    return future;
  }

  Future<FeatureUiState<T>> _executeUseCase(Q query, String key, int startEpochMs) async {
    final sw = Stopwatch()..start();
    try {
      final result = await useCase(query);
      sw.stop();
      if (_disposed) {
        return FeatureUiState<T>(
          status: ViewStatus.error,
          errorCode: DomainFailureCode.cancelled,
          errorMessage: 'ViewModel disposed while load was in flight',
        );
      }
      if (result.isSuccess && result.value != null) {
        _cache[key] = _CacheEntry<T>(result.value as T, startEpochMs);
        final ready = FeatureUiState<T>(
          status: ViewStatus.ready,
          data: result.value,
          fromCache: false,
          renderDurationUs: sw.elapsedMicroseconds,
        );
        _emit(ready);
        return ready;
      }
      final fail = FeatureUiState<T>(
        status: ViewStatus.error,
        errorCode: result.errorCode ?? DomainFailureCode.dependencyFailure,
        errorMessage: result.errorMessage ?? 'Use case failed',
        renderDurationUs: sw.elapsedMicroseconds,
      );
      _emit(fail);
      return fail;
    } catch (e) {
      sw.stop();
      final err = FeatureUiState<T>(
        status: ViewStatus.error,
        errorCode: DomainFailureCode.dependencyFailure,
        errorMessage: e.toString(),
        renderDurationUs: sw.elapsedMicroseconds,
      );
      _emit(err);
      return err;
    } finally {
      _inFlight.remove(key);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
