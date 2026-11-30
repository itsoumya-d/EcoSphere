import 'dart:async';

/// HTTP request methods supported by the client coordinator.
enum RestHttpMethod { get, post, put, delete, patch }

/// Represents an outgoing REST API request with typed metadata.
class RestApiRequest {
  final String endpoint;
  final RestHttpMethod method;
  final Map<String, String> headers;
  final Map<String, dynamic>? body;
  final Duration timeout;
  final String? idempotencyKey;

  RestApiRequest({
    required this.endpoint,
    this.method = RestHttpMethod.get,
    Map<String, String>? headers,
    this.body,
    this.timeout = const Duration(seconds: 10),
    this.idempotencyKey,
  }) : headers = headers ?? {} {
    if (endpoint.trim().isEmpty) {
      throw ArgumentError('Endpoint cannot be empty');
    }
    if (!endpoint.startsWith('/') &&
        !endpoint.startsWith('http://') &&
        !endpoint.startsWith('https://')) {
      throw ArgumentError('Malformed endpoint URL: $endpoint');
    }
  }

  String get cacheKey =>
      idempotencyKey ?? '${method.name.toUpperCase()}:$endpoint';
}

/// Represents an incoming HTTP response.
class RestApiResponse {
  final int statusCode;
  final Map<String, dynamic> data;
  final Map<String, String> headers;

  const RestApiResponse({
    required this.statusCode,
    required this.data,
    this.headers = const {},
  });

  bool get isSuccess => statusCode >= 200 && statusCode < 300;
}

/// Typed exceptions for REST API operations.
class RestApiException implements Exception {
  final String message;
  final int? statusCode;

  const RestApiException(this.message, [this.statusCode]);

  @override
  String toString() => 'RestApiException: $message (status: $statusCode)';
}

class NetworkTimeoutException extends RestApiException {
  const NetworkTimeoutException(String message) : super(message, 408);
}

class UnauthorizedException extends RestApiException {
  const UnauthorizedException(String message) : super(message, 401);
}

class RateLimitExceededException extends RestApiException {
  const RateLimitExceededException(String message) : super(message, 429);
}

class ServerFailureException extends RestApiException {
  const ServerFailureException(String message, int statusCode)
      : super(message, statusCode);
}

typedef RestHttpTransport = Future<RestApiResponse> Function(
    RestApiRequest request);

/// Coordinates REST API data flow, authentication injection, error handling,
/// in-flight request deduplication, and exponential backoff retries.
class RestApiClientCoordinator {
  String? _authToken;
  final Map<String, Future<RestApiResponse>> _inflightRequests = {};
  final Map<String, RestApiResponse> _responseCache = {};
  final int maxRetries;
  final Duration initialRetryDelay;

  RestApiClientCoordinator({
    String? initialToken,
    this.maxRetries = 3,
    this.initialRetryDelay = const Duration(milliseconds: 20),
  }) : _authToken = initialToken;

  void setAuthToken(String? token) {
    _authToken = token?.trim().isEmpty == true ? null : token?.trim();
  }

  String? get authToken => _authToken;

  bool get hasValidAuthToken => _authToken != null && _authToken!.isNotEmpty;

  void clearCache() {
    _responseCache.clear();
  }

  /// Dispatches an API request with authentication, deduplication, and retry policies.
  Future<RestApiResponse> execute(
    RestApiRequest request, {
    required RestHttpTransport transport,
    bool enableCache = false,
  }) async {
    final key = request.cacheKey;

    if (enableCache &&
        request.method == RestHttpMethod.get &&
        _responseCache.containsKey(key)) {
      return _responseCache[key]!;
    }

    // Deduplicate in-flight concurrent requests with the same key
    if (_inflightRequests.containsKey(key)) {
      return await _inflightRequests[key]!;
    }

    final future = _executeWithRetry(request, transport);
    _inflightRequests[key] = future;

    try {
      final response = await future;
      if (enableCache &&
          request.method == RestHttpMethod.get &&
          response.isSuccess) {
        _responseCache[key] = response;
      }
      return response;
    } finally {
      _inflightRequests.remove(key);
    }
  }

  Future<RestApiResponse> _executeWithRetry(
    RestApiRequest request,
    RestHttpTransport transport,
  ) async {
    int attempts = 0;
    Duration currentDelay = initialRetryDelay;

    while (true) {
      attempts++;
      final enrichedHeaders = Map<String, String>.from(request.headers);
      if (_authToken != null) {
        enrichedHeaders['Authorization'] = 'Bearer $_authToken';
      }

      final outbound = RestApiRequest(
        endpoint: request.endpoint,
        method: request.method,
        headers: enrichedHeaders,
        body: request.body,
        timeout: request.timeout,
        idempotencyKey: request.idempotencyKey,
      );

      try {
        final response = await transport(outbound);

        if (response.statusCode == 401) {
          throw const UnauthorizedException(
              'Authorization token expired or invalid');
        }
        if (response.statusCode == 429) {
          if (attempts > maxRetries) {
            throw const RateLimitExceededException(
                'Rate limit exceeded; maximum retries reached');
          }
          await Future.delayed(currentDelay);
          currentDelay *= 2;
          continue;
        }
        if (response.statusCode >= 500) {
          if (attempts > maxRetries) {
            throw ServerFailureException(
                'Server error response ${response.statusCode}',
                response.statusCode);
          }
          await Future.delayed(currentDelay);
          currentDelay *= 2;
          continue;
        }

        return response;
      } on TimeoutException {
        if (attempts > maxRetries) {
          throw const NetworkTimeoutException(
              'Connection timed out during API dispatch');
        }
        await Future.delayed(currentDelay);
        currentDelay *= 2;
      }
    }
  }
}
