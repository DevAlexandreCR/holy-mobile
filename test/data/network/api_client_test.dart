import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holyverso/core/config/app_config.dart';
import 'package:holyverso/data/auth/auth_api_client.dart';
import 'package:holyverso/data/auth/auth_repository.dart';
import 'package:holyverso/data/auth/models/auth_restore_result.dart';
import 'package:holyverso/data/auth/token_storage.dart';
import 'package:holyverso/data/network/api_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('dioProvider auth-expiry interceptor', () {
    test('503 does not end the session', () async {
      final repository = await _runRequest(statusCode: 503, code: 'SERVICE_UNAVAILABLE');
      expect(repository.clearSessionCalled, isFalse);
    });

    test('bare 401 without a code does not end the session', () async {
      final repository = await _runRequest(statusCode: 401);
      expect(repository.clearSessionCalled, isFalse);
    });

    test('401 INVALID_TOKEN ends the session', () async {
      final repository = await _runRequest(
        statusCode: 401,
        code: 'INVALID_TOKEN',
      );
      expect(repository.clearSessionCalled, isTrue);
    });
  });
}

Future<_FakeAuthRepository> _runRequest({
  required int statusCode,
  String? code,
}) async {
  final repository = _FakeAuthRepository();
  final container = ProviderContainer(
    overrides: [
      appConfigProvider.overrideWithValue(_testConfig()),
      authTokenServiceProvider.overrideWithValue(_FakeAuthTokenService()),
      authRepositoryProvider.overrideWithValue(repository),
    ],
  );
  addTearDown(container.dispose);

  final dio = container.read(dioProvider);
  dio.httpClientAdapter = _StatusHttpClientAdapter(
    statusCode: statusCode,
    code: code,
  );

  try {
    await dio.get('/verse/today');
  } on DioException {
    // expected: the request always fails in this test
  }

  await Future<void>.delayed(Duration.zero);
  return repository;
}

AppConfig _testConfig() {
  return const AppConfig(
    baseApiUrl: 'https://api.holyverso.test',
    requestTimeout: Duration(seconds: 15),
    genericErrorMessage: 'Ocurrió un error inesperado.',
    networkErrorMessage: 'Sin conexión a internet.',
    firebaseOptions: null,
    termsUrl: null,
    privacyPolicyUrl: null,
    contactUrl: null,
  );
}

class _StatusHttpClientAdapter implements HttpClientAdapter {
  _StatusHttpClientAdapter({required this.statusCode, this.code});

  final int statusCode;
  final String? code;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = code == null
        ? '{}'
        : jsonEncode({
            'error': {'code': code, 'message': code},
          });
    return ResponseBody.fromString(
      body,
      statusCode,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _FakeAuthRepository extends AuthRepository {
  _FakeAuthRepository() : super(AuthApiClient(Dio()), AuthTokenService());

  bool clearSessionCalled = false;

  @override
  Future<AuthRestoreResult> restoreSession() async =>
      AuthRestoreResult.missing();

  @override
  Future<void> clearSession() async {
    clearSessionCalled = true;
  }
}

class _FakeAuthTokenService extends AuthTokenService {
  @override
  Future<String?> readToken() async => 'stored-token';

  @override
  Future<void> saveToken(String token) async {}

  @override
  Future<String?> readSessionSnapshot() async => null;

  @override
  Future<void> saveSessionSnapshot(String snapshot) async {}

  @override
  Future<void> clearToken() async {}

  @override
  Future<void> clearSessionSnapshot() async {}
}
