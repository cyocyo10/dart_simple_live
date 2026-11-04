import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:simple_live_core/src/common/core_log.dart';
import 'package:simple_live_core/src/common/custom_interceptor.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/douyu_site.dart';
import 'package:simple_live_core/src/douyu_utils.dart';
import 'package:simple_live_core/src/model/live_room_detail.dart';
import 'package:simple_live_core/src/model/live_play_quality.dart';
import 'package:test/test.dart';

const _did = '0123456789abcdef0123456789abcdef';
const _otherDid = 'abcdef0123456789abcdef012345678901';

Map<String, dynamic> _descriptor([String marker = 'fixture']) => {
  'error': 0,
  'data': {
    'key': 'fixture-key',
    'rand_str': 'fixture-seed',
    'enc_data': marker,
    'enc_time': 1000,
    'expire_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
    'is_special': 1,
  },
};

Map<String, dynamic> _play({Object error = 0, Object rate = 0}) => {
  'error': error,
  'data': {
    'rate': rate,
    'streamStatus': 1,
    'multirates': [
      {'name': '原画', 'rate': rate},
    ],
    'cdnsWithName': [
      {'cdn': 'fixture-cdn'},
    ],
    'rtmp_url': 'https://cdn.example.test/live',
    'rtmp_live': 'fixture.flv',
  },
};

LiveRoomDetail _room() => LiveRoomDetail(
  roomId: '24422',
  title: '',
  cover: '',
  userName: '',
  userAvatar: '',
  online: 0,
  status: true,
  url: '',
);

void main() {
  late Dio original;
  setUp(() {
    CoreLog.enableLog = false;
    original = HttpClient.instance.dio;
    DouyuUtils.accountCookie = 'fixture_reset=1';
    DouyuUtils.accountCookie = '';
  });
  tearDown(() {
    DouyuUtils.accountCookie = '';
    HttpClient.instance.dio = original;
  });

  void mock(FutureOr<dynamic> Function(RequestOptions) response) {
    HttpClient.instance.dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) async {
            try {
              handler.resolve(
                Response(
                  requestOptions: request,
                  statusCode: 200,
                  data: await response(request),
                ),
              );
            } catch (error) {
              handler.reject(
                DioException(requestOptions: request, error: error),
              );
            }
          },
        ),
      );
  }

  test('登录 Cookie 的 DID 用于描述符、签名及播放请求头', () async {
    DouyuUtils.accountCookie = 'dy_auth=fixture-session; dy_did=$_did';
    mock((request) {
      expect(request.queryParameters['did'], _did);
      expect(request.headers['cookie'], contains('dy_did=$_did'));
      return _descriptor();
    });
    final form = Uri.splitQueryString(
      await DouyuUtils.buildSignedData(roomId: '24422', forceRefresh: true),
    );
    expect(form['did'], _did);
    expect(
      DouyuUtils.playbackHeaders('24422')['cookie'],
      contains('dy_did=$_did'),
    );
  });

  test('发送的 Cookie 去控制字符、重复项和 passport 专用 LTP0', () {
    DouyuUtils.accountCookie =
        'Cookie: dy_auth=old; dy_auth=fixture-session;\n dy_did=$_did; LTP0=fixture-renewal; invalid name=x';
    final cookie = DouyuUtils.cookieHeader();
    expect(cookie, contains('dy_auth=fixture-session'));
    expect(cookie, isNot(contains('dy_auth=old')));
    expect(cookie, isNot(contains('LTP0')));
    expect(cookie, isNot(contains('invalid name')));
    expect(cookie, isNot(contains('\n')));
  });

  test('同 DID 更新登录凭据后不复用旧描述符', () async {
    var fetches = 0;
    mock((request) => _descriptor('key-${++fetches}'));
    DouyuUtils.accountCookie = 'dy_auth=fixture-a; dy_did=$_did';
    final first = Uri.splitQueryString(
      await DouyuUtils.buildSignedData(roomId: '24422', forceRefresh: true),
    );
    DouyuUtils.accountCookie = 'dy_auth=fixture-b; dy_did=$_did';
    final second = Uri.splitQueryString(
      await DouyuUtils.buildSignedData(roomId: '24422'),
    );
    expect(first['enc_data'], 'key-1');
    expect(second['enc_data'], 'key-2');
    expect(fetches, 2);
  });

  test('旧身份迟到的描述符不能用于新身份取流', () async {
    final started = Completer<void>();
    final delayed = Completer<Map<String, dynamic>>();
    final playCookies = <String>[];
    mock((request) {
      final cookie = request.headers['cookie'].toString();
      if (request.uri.path.endsWith('/getEncryption')) {
        if (cookie.contains('fixture-a')) {
          if (!started.isCompleted) started.complete();
          return delayed.future;
        }
        return _descriptor('key-b');
      }
      final form = Uri.splitQueryString(request.data as String);
      playCookies.add(cookie);
      expect(cookie, contains('fixture-b'));
      expect(form['enc_data'], 'key-b');
      expect(form['did'], _otherDid);
      return _play();
    });
    DouyuUtils.accountCookie = 'dy_auth=fixture-a; dy_did=$_did';
    final pending = DouyuSite().getPlayQualites(detail: _room());
    await started.future;
    DouyuUtils.accountCookie = 'dy_auth=fixture-b; dy_did=$_otherDid';
    delayed.complete(_descriptor('key-a'));
    expect(await pending, hasLength(1));
    expect(playCookies, hasLength(1));
  });

  test('字符串 error/rate 正常解析而非误报清晰度失败', () async {
    mock(
      (request) => request.uri.path.endsWith('/getEncryption')
          ? _descriptor()
          : _play(error: '0', rate: '0'),
    );
    final quality = (await DouyuSite().getPlayQualites(detail: _room())).single;
    expect((quality.data as DouyuPlayData).rate, 0);
  });

  test('缺少 multirates 但实际可播放时保留默认档', () async {
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      final response = _play();
      (response['data'] as Map).remove('multirates');
      return response;
    });
    final qualities = await DouyuSite().getPlayQualites(detail: _room());
    expect(qualities, hasLength(1));
    expect((qualities.single.data as DouyuPlayData).rate, 0);
  });

  test('匿名清晰度、所选档位和媒体请求头使用同一 DID', () async {
    var encryptions = 0;
    var plays = 0;
    final did = DouyuUtils.deviceId;
    mock((request) {
      expect(request.headers['cookie'], 'dy_did=$did; acf_did=$did');
      if (request.uri.path.endsWith('/getEncryption')) {
        encryptions++;
        expect(request.queryParameters['did'], did);
        return _descriptor();
      }
      final form = Uri.splitQueryString(request.data as String);
      expect(form['did'], did);
      expect(form['rate'], plays++ == 0 ? '-1' : '0');
      return _play();
    });
    final site = DouyuSite();
    final quality = (await site.getPlayQualites(detail: _room())).single;
    final result = await site.getPlayUrls(detail: _room(), quality: quality);
    expect(result.urls, ['https://cdn.example.test/live/fixture.flv']);
    expect(result.headers?['cookie'], 'dy_did=$did; acf_did=$did');
    expect(encryptions, 1);
    expect(plays, 2);
  });

  test('相同登录态的并发请求共享一次描述符刷新', () async {
    var fetches = 0;
    final delayed = Completer<Map<String, dynamic>>();
    mock((request) {
      fetches++;
      return delayed.future;
    });
    DouyuUtils.accountCookie = 'dy_auth=fixture-session; dy_did=$_did';
    final a = DouyuUtils.buildSignedData(roomId: '24422');
    final b = DouyuUtils.buildSignedData(roomId: '63136');
    await Future<void>.delayed(Duration.zero);
    delayed.complete(_descriptor());
    expect(await Future.wait([a, b]), hasLength(2));
    expect(fetches, 1);
  });

  test('新身份先完成时旧刷新既不签名也不覆盖新缓存', () async {
    final started = Completer<void>();
    final delayed = Completer<Map<String, dynamic>>();
    var newFetches = 0;
    mock((request) {
      if (request.headers['cookie'].toString().contains('fixture-a')) {
        started.complete();
        return delayed.future;
      }
      newFetches++;
      return _descriptor('key-b');
    });
    DouyuUtils.accountCookie = 'dy_auth=fixture-a; dy_did=$_did';
    final old = DouyuUtils.buildSignedData(roomId: '24422');
    final oldCheck = expectLater(
      old,
      throwsA(
        isA<DouyuApiException>().having(
          (e) => e.code,
          'code',
          'identity_changed',
        ),
      ),
    );
    await started.future;
    DouyuUtils.accountCookie = 'dy_auth=fixture-b; dy_did=$_otherDid';
    await DouyuUtils.buildSignedData(roomId: '24422');
    delayed.complete(_descriptor('key-a'));
    await oldCheck;
    final result = Uri.splitQueryString(
      await DouyuUtils.buildSignedData(roomId: '63136'),
    );
    expect(result['enc_data'], 'key-b');
    expect(newFetches, 1);
  });

  test('取流响应迟到且账号切换时丢弃旧响应重试新身份', () async {
    final started = Completer<void>();
    final delayed = Completer<Map<String, dynamic>>();
    var posts = 0;
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      posts++;
      if (request.headers['cookie'].toString().contains('fixture-a')) {
        started.complete();
        return delayed.future;
      }
      final play = _play();
      (play['data']['multirates'] as List).single['name'] = '新账号清晰度';
      return play;
    });
    DouyuUtils.accountCookie = 'dy_auth=fixture-a; dy_did=$_did';
    final pending = DouyuSite().getPlayQualites(detail: _room());
    await started.future;
    DouyuUtils.accountCookie = 'dy_auth=fixture-b; dy_did=$_otherDid';
    delayed.complete(_play());
    expect((await pending).single.quality, '新账号清晰度');
    expect(posts, 2);
  });

  test('缺少列表且没有真实流不会伪造默认清晰度', () async {
    mock(
      (request) => request.uri.path.endsWith('/getEncryption')
          ? _descriptor()
          : {'error': 0, 'data': {}},
    );
    await expectLater(
      DouyuSite().getPlayQualites(detail: _room()),
      throwsA(
        isA<DouyuApiException>().having(
          (e) => e.code,
          'code',
          'qualities_empty',
        ),
      ),
    );
  });

  test('停播状态即使残留清晰度和链接也不能当作可播', () async {
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      final response = _play();
      response['data']['streamStatus'] = '0';
      return response;
    });
    await expectLater(
      DouyuSite().getPlayQualites(detail: _room()),
      throwsA(
        isA<DouyuApiException>().having(
          (e) => e.code,
          'code',
          'stream_unavailable',
        ),
      ),
    );
  });

  test('非整数轮数和过期描述符在发取流请求前拒绝', () async {
    for (final bad in [0, 4097, 1.5, double.nan]) {
      mock((request) {
        expect(request.uri.path.endsWith('/getEncryption'), isTrue);
        final response = _descriptor();
        response['data']['enc_time'] = bad;
        return response;
      });
      await expectLater(
        DouyuUtils.buildSignedData(roomId: '24422', forceRefresh: true),
        throwsA(
          isA<DouyuApiException>().having((e) => e.code, 'code', 'sign_rounds'),
        ),
      );
    }
    mock((request) {
      final response = _descriptor();
      response['data']['expire_at'] =
          DateTime.now().millisecondsSinceEpoch ~/ 1000;
      return response;
    });
    await expectLater(
      DouyuUtils.buildSignedData(roomId: '24422', forceRefresh: true),
      throwsA(
        isA<DouyuApiException>().having((e) => e.code, 'code', 'sign_expired'),
      ),
    );
  });

  test('API错误保留安全数值且不附带任意服务端文本', () async {
    var plays = 0;
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      plays++;
      return {
        'error': -9,
        'msg': 'fixture-private-cookie-and-token',
        'data': {},
      };
    });
    await expectLater(
      DouyuSite().getPlayQualites(detail: _room()),
      throwsA(
        isA<DouyuApiException>()
            .having((e) => e.code, 'code', 'play_api')
            .having((e) => e.apiCode, 'apiCode', -9)
            .having(
              (e) => e.toString(),
              'safeText',
              isNot(contains('fixture-private')),
            ),
      ),
    );
    expect(plays, 2);
  });

  test('HTTP失败区别签名和取流阶段且不把403当匿名成功', () async {
    for (final phase in ['sign', 'play']) {
      DouyuUtils.accountCookie = 'dy_auth=fixture-$phase; dy_did=$_did';
      var failures = 0;
      HttpClient.instance.dio = Dio()
        ..httpClientAdapter = _Adapter((request) {
          if (phase == 'play' && request.uri.path.endsWith('/getEncryption')) {
            return ResponseBody.fromString(
              jsonEncode(_descriptor()),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }
          failures++;
          return ResponseBody.fromString(
            'fixture-private-cookie-and-token',
            403,
          );
        });
      await expectLater(
        DouyuSite().getPlayQualites(detail: _room()),
        throwsA(
          isA<DouyuApiException>()
              .having((e) => e.code, 'code', '${phase}_http')
              .having((e) => e.httpStatus, 'HTTP', 403)
              .having(
                (e) => e.toString(),
                'safeText',
                isNot(contains('fixture-private')),
              ),
        ),
      );
      expect(failures, 2);
      expect(DouyuUtils.accountCookie, contains('fixture-$phase'));
    }
  });

  test('所有CDN失败时返回明确原因，不吞成空地址', () async {
    mock(
      (request) => request.uri.path.endsWith('/getEncryption')
          ? _descriptor()
          : _play(error: -9),
    );
    await expectLater(
      DouyuSite().getPlayUrls(
        detail: _room(),
        quality: LivePlayQuality(
          quality: '原画',
          data: DouyuPlayData(0, ['cdn-a', 'cdn-b']),
        ),
      ),
      throwsA(isA<DouyuApiException>().having((e) => e.apiCode, 'apiCode', -9)),
    );
  });

  test('多CDN一条失败仍保留其它有效线路及账号请求头', () async {
    DouyuUtils.accountCookie = 'dy_auth=fixture-session; dy_did=$_did';
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      final form = Uri.splitQueryString(request.data as String);
      return _play(error: form['cdn'] == 'cdn-bad' ? -9 : 0);
    });
    final result = await DouyuSite().getPlayUrls(
      detail: _room(),
      quality: LivePlayQuality(
        quality: '原画',
        data: DouyuPlayData(0, ['cdn-bad', 'cdn-good']),
      ),
    );
    expect(result.urls, hasLength(1));
    expect(result.headers?['cookie'], contains('dy_did=$_did'));
  });

  test('详细HTTP诊断也不输出Cookie、签名、原始消息或响应', () async {
    final originalCallback = CoreLog.onPrintLog;
    final originalType = CoreLog.requestLogType;
    final messages = <String>[];
    CoreLog.enableLog = true;
    CoreLog.requestLogType = RequestLogType.all;
    CoreLog.onPrintLog = (_, message) => messages.add(message);
    try {
      DouyuUtils.accountCookie = 'dy_auth=fixture-private-cookie; dy_did=$_did';
      HttpClient.instance.dio = Dio()
        ..interceptors.add(CustomInterceptor())
        ..httpClientAdapter = _Adapter(
          (request) => ResponseBody.fromString(
            jsonEncode(
              request.uri.path.endsWith('/getEncryption')
                  ? _descriptor('fixture-private-descriptor')
                  : {'error': -9, 'msg': 'fixture-private-response'},
            ),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          ),
        );
      await expectLater(
        DouyuSite().getPlayQualites(detail: _room()),
        throwsA(isA<DouyuApiException>()),
      );
      final log = messages.join('\n');
      expect(log, contains('phase=sign'));
      expect(log, contains('rounds=1000'));
      expect(log, contains('phase=play'));
      expect(log, contains('api_error=-9'));
      expect(log, isNot(contains('fixture-private')));
      expect(log, isNot(contains(_did)));
      expect(log, isNot(contains('auth=')));
    } finally {
      CoreLog.enableLog = false;
      CoreLog.onPrintLog = originalCallback;
      CoreLog.requestLogType = originalType;
    }
  });

  test('只有明确JWT过期才判定过期，不根据opaque令牌或无效JWT猜测', () {
    String jwt(Object expiry) =>
        'e30.${base64Url.encode(utf8.encode(jsonEncode({'exp': expiry}))).replaceAll('=', '')}.fixture';
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    DouyuUtils.accountCookie = 'acf_jwt_token=${jwt(now - 30)}';
    expect(DouyuUtils.isAccountSessionKnownExpired, isTrue);
    DouyuUtils.accountCookie = 'acf_jwt_token=${jwt(now + 600)}';
    expect(DouyuUtils.isAccountSessionKnownExpired, isFalse);
    for (final cookie in [
      'dy_auth=opaque-token',
      'acf_auth=bad.payload.fixture',
      'acf_uid=123',
      '',
      'acf_jwt_token=${jwt(now - 30)}; dy_auth=opaque-may-still-work',
    ]) {
      DouyuUtils.accountCookie = cookie;
      expect(DouyuUtils.isAccountSessionKnownExpired, isFalse);
    }
  });

  test('已知过期且公开链路失败时明确提示登录过期，不删除Cookie', () async {
    final expiry = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 30;
    final jwt =
        'e30.${base64Url.encode(utf8.encode(jsonEncode({'exp': expiry}))).replaceAll('=', '')}.fixture';
    DouyuUtils.accountCookie = 'acf_auth=$jwt; dy_did=$_did';
    final saved = DouyuUtils.accountCookie;
    mock(
      (request) => request.uri.path.endsWith('/getEncryption')
          ? _descriptor()
          : _play(error: -5),
    );
    await expectLater(
      DouyuSite().getPlayQualites(detail: _room()),
      throwsA(
        isA<DouyuApiException>().having(
          (e) => e.code,
          'code',
          'session_expired',
        ),
      ),
    );
    expect(DouyuUtils.accountCookie, saved);
  });
}

class _Adapter implements HttpClientAdapter {
  final ResponseBody Function(RequestOptions) response;
  _Adapter(this.response);
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => response(options);
  @override
  void close({bool force = false}) {}
}
