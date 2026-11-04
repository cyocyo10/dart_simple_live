import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:simple_live_core/src/common/core_error.dart';
import 'package:simple_live_core/src/common/http_client.dart';

/// 斗鱼 H5 取流签名：getEncryption 服务端描述符 + 纯 Dart MD5，无 JS 依赖。
/// 斗鱼 H5 流地址带 wsAuth 短签名(5 分钟)，断流重连需重新走签名取流。
/// 移植自 pure_live 的纯 Dart 实现。
class DouyuUtils {
  static const String _apiGetEncryption =
      'https://www.douyu.com/wgapi/livenc/liveweb/websec/getEncryption';
  // 支持超过旧版 16 轮的描述符，同时限制异常响应的 CPU 开销。
  static const int _maximumHashRounds = 4096;
  static const int _expirySafetySeconds = 30;
  static const int _maximumCacheAgeSeconds = 5 * 60;

  static const String userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/128.0.0.0 Safari/537.36';

  static ({_DouyuIdentity identity, Map<String, dynamic> key, int at})? _cache;
  static ({_DouyuIdentity identity, Future<Map<String, dynamic>> future})?
  _refresh;
  static final String _sessionDeviceId = generateDeviceId();
  static String _accountCookie = '';
  static int _accountGeneration = 0;

  /// 保存规范化 Cookie；登录变化时隔离描述符和在途请求，不修改持久化账号。
  static String get accountCookie => _accountCookie;
  static set accountCookie(String value) {
    final normalized = normalizeCookie(value);
    if (_accountCookie == normalized) return;
    _accountCookie = normalized;
    _accountGeneration++;
    _cache = null;
  }

  /// 可用于丢弃跨账号切换的迟到结果，不暴露账号内容。
  static int get accountRevision => _accountGeneration;

  /// 登录设备优先，匿名请求才使用进程 DID。
  static String get deviceId =>
      _cookieFields(_accountCookie)['dy_did'] ?? _sessionDeviceId;

  static int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  static bool isEncryptionKeyUsable(
    Map<String, dynamic> value, {
    required int nowSeconds,
    int safetySeconds = _expirySafetySeconds,
  }) => _descriptorFailure(value, nowSeconds, safetySeconds) == null;

  static String? _descriptorFailure(
    Map<String, dynamic> value,
    int now,
    int safety,
  ) {
    final expiresAt = _asInt(value['expire_at']);
    final rounds = _asInt(value['enc_time']);
    if (rounds == null || rounds < 1 || rounds > _maximumHashRounds) {
      return 'sign_rounds';
    }
    if (expiresAt == null) return 'sign_fields';
    if (expiresAt <= now + safety) return 'sign_expired';
    if (!_nonEmpty(value['key']) ||
        !_nonEmpty(value['rand_str']) ||
        !_nonEmpty(value['enc_data'])) {
      return 'sign_fields';
    }
    return null;
  }

  static _DouyuIdentity _identity({bool anonymous = false}) => (
    cookie: cookieHeader(anonymous: anonymous),
    did: anonymous ? _sessionDeviceId : deviceId,
    generation: _accountGeneration,
    anonymous: anonymous,
  );

  static Future<Map<String, dynamic>> _keyFor(
    _DouyuIdentity identity, {
    bool forceRefresh = false,
  }) {
    final cached = _cache;
    final now = _nowSeconds();
    if (!forceRefresh &&
        cached != null &&
        cached.identity == identity &&
        now >= cached.at &&
        now - cached.at < _maximumCacheAgeSeconds &&
        isEncryptionKeyUsable(cached.key, nowSeconds: now)) {
      return Future.value(cached.key);
    }
    final running = _refresh;
    if (running != null && running.identity == identity) return running.future;
    late final Future<Map<String, dynamic>> future;
    future = () async {
      try {
        final response = await HttpClient.instance.getJson(
          _apiGetEncryption,
          queryParameters: {'did': identity.did},
          header: _headers('', identity.cookie),
        );
        final root = decodeResponse(response, phase: 'sign');
        final code = _asInt(root['error'] ?? root['code']);
        if (code != null && code != 0) {
          throw DouyuApiException('sign_api', apiCode: code);
        }
        final rawData = root['data'];
        if (rawData is! Map) throw const DouyuApiException('sign_fields');
        final data = Map<String, dynamic>.from(rawData);
        final failure = _descriptorFailure(
          data,
          _nowSeconds(),
          _expirySafetySeconds,
        );
        if (failure != null) throw DouyuApiException(failure);
        if (_identity(anonymous: identity.anonymous) == identity) {
          _cache = (identity: identity, key: data, at: _nowSeconds());
        }
        return data;
      } catch (error) {
        throw requestFailure(error, phase: 'sign');
      } finally {
        if (identical(_refresh?.future, future)) _refresh = null;
      }
    }();
    _refresh = (identity: identity, future: future);
    return future;
  }

  static String generateDeviceId({Random? random}) {
    final source = random ?? Random.secure();
    return List<String>.generate(
      32,
      (_) => source.nextInt(16).toRadixString(16),
    ).join();
  }

  static Map<String, String> _headers(String roomId, String cookie) => {
    'accept': 'application/json, text/plain, */*',
    'accept-language': 'zh-CN,zh;q=0.9,en;q=0.7',
    'origin': 'https://www.douyu.com',
    'referer': roomId.isEmpty
        ? 'https://www.douyu.com/'
        : 'https://www.douyu.com/$roomId',
    'user-agent': userAgent,
    'cookie': cookie,
  };

  static Map<String, String> requestHeaders([String roomId = '']) =>
      _headers(roomId, cookieHeader());

  static Map<String, String> playbackHeaders(
    String roomId, {
    bool anonymous = false,
  }) => _headers(roomId, cookieHeader(anonymous: anonymous));

  static const _sessionFields = ['dy_auth', 'acf_auth', 'acf_jwt_token'];

  static bool get hasAccountSession {
    final fields = _cookieFields(_accountCookie);
    return _sessionFields.any((name) => fields[name]?.isNotEmpty == true);
  }

  /// 只判断带明确 exp 的 JWT。opaque Cookie 的失效只能由取流结果判断，
  /// 不能把保存时长、UID 存在或解析失败当成真实登录有效期。
  static bool get isAccountSessionKnownExpired {
    final fields = _cookieFields(_accountCookie);
    final tokens = _sessionFields
        .map((name) => fields[name])
        .whereType<String>()
        .toList();
    if (tokens.isEmpty) return false;
    for (final token in tokens) {
      try {
        final parts = token.split('.');
        if (parts.length != 3) return false;
        final payload = jsonDecode(
          utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
        );
        final expiry = payload is Map ? _asInt(payload['exp']) : null;
        if (expiry == null || expiry > _nowSeconds()) return false;
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  static String normalizeCookie(String value) => value
      .replaceAll(RegExp(r'[\u0000-\u001F\u007F]'), '')
      .trim()
      .replaceFirst(RegExp(r'^Cookie:\s*', caseSensitive: false), '')
      .trim();

  static Map<String, String> _cookieFields(String cookie) {
    final fields = <String, String>{};
    for (final part in normalizeCookie(cookie).split(';')) {
      final separator = part.indexOf('=');
      if (separator <= 0) continue;
      final name = part.substring(0, separator).trim();
      final value = part.substring(separator + 1).trim();
      if (!RegExp(r"^[A-Za-z0-9_!#$%&'*+.^`|~-]+$").hasMatch(name)) continue;
      // Cookie 字段名保持原样；DID 常见的大小写变体统一处理。
      final key = {'dy_did', 'acf_did'}.contains(name.toLowerCase())
          ? name.toLowerCase()
          : name;
      if (value.isEmpty) {
        fields.remove(key);
      } else {
        fields[key] = value;
      }
    }
    return fields;
  }

  static String cookieHeader({bool anonymous = false}) {
    final fields = anonymous
        ? <String, String>{}
        : _cookieFields(_accountCookie);
    final did = fields['dy_did'] ?? _sessionDeviceId;
    return [
      'dy_did=$did',
      'acf_did=$did',
      for (final field in fields.entries)
        if (!{'dy_did', 'acf_did', 'ltp0'}.contains(field.key.toLowerCase()))
          '${field.key}=${field.value}',
    ].join('; ');
  }

  /// 表单和请求头由同一份账号快照生成，不能把 A 的描述符配给 B 的 Cookie。
  static Future<DouyuSignedRequest> buildSignedRequest({
    required String roomId,
    int rate = -1,
    String cdn = '',
    bool forceRefresh = false,
    bool anonymous = false,
  }) async {
    final identity = _identity(anonymous: anonymous);
    final key = await _keyFor(identity, forceRefresh: forceRefresh);
    if (_identity(anonymous: anonymous) != identity) {
      throw const DouyuApiException('identity_changed');
    }
    return DouyuSignedRequest._(
      _sign(key, roomId: roomId, rate: rate, cdn: cdn, did: identity.did),
      _headers(roomId, identity.cookie),
      identity.generation,
    );
  }

  /// 构建 getH5PlayV1 的表单字符串。
  static Future<String> buildSignedData({
    required String roomId,
    int rate = -1,
    String cdn = '',
    bool forceRefresh = false,
  }) async {
    return (await buildSignedRequest(
      roomId: roomId,
      rate: rate,
      cdn: cdn,
      forceRefresh: forceRefresh,
    )).data;
  }

  static String _sign(
    Map<String, dynamic> key, {
    required String roomId,
    required int rate,
    required String cdn,
    required String did,
  }) {
    final keyStr = key['key'].toString();
    final randStr = key['rand_str'].toString();
    final encTime = _asInt(key['enc_time'])!;
    final isSpecial = _asInt(key['is_special']) == 1;
    final tt = _nowSeconds();
    final salt = isSpecial ? '' : '$roomId$tt';

    var secret = randStr;
    for (var index = 0; index < encTime; index++) {
      secret = md5.convert(utf8.encode('$secret$keyStr')).toString();
    }
    final auth = md5.convert(utf8.encode('$secret$keyStr$salt')).toString();
    return Uri(
      queryParameters: <String, String>{
        'enc_data': key['enc_data'].toString(),
        'tt': tt.toString(),
        'did': did,
        'auth': auth,
        'cdn': cdn,
        'rate': rate.toString(),
        'hevc': '0',
        'fa': '0',
        'ive': '0',
        'ver': 'Douyu_new',
        'iar': '0',
      },
    ).query;
  }

  static Map<String, dynamic> decodeResponse(
    dynamic response, {
    required String phase,
  }) {
    if (response is String) {
      try {
        response = jsonDecode(response);
      } catch (_) {
        throw DouyuApiException('${phase}_json');
      }
    }
    if (response is! Map) throw DouyuApiException('${phase}_json');
    return Map<String, dynamic>.from(response);
  }

  /// 只记录固定原因码和数值状态，不传播平台响应或凭据。
  static DouyuApiException requestFailure(
    Object error, {
    required String phase,
  }) {
    if (error is DouyuApiException) return error;
    if (error is CoreError) {
      return DouyuApiException('${phase}_http', httpStatus: error.statusCode);
    }
    return DouyuApiException('${phase}_unexpected');
  }

  static int? _asInt(dynamic value) {
    if (value is num) {
      return value.isFinite && value == value.roundToDouble()
          ? value.toInt()
          : null;
    }
    return int.tryParse(value?.toString() ?? '');
  }

  static bool _nonEmpty(dynamic value) =>
      value?.toString().trim().isNotEmpty == true;
}

typedef _DouyuIdentity = ({
  String cookie,
  String did,
  int generation,
  bool anonymous,
});

class DouyuSignedRequest {
  final String data;
  final Map<String, String> headers;
  final int _generation;
  DouyuSignedRequest._(this.data, Map<String, String> headers, this._generation)
    : headers = Map.unmodifiable(headers);
  bool get isCurrent => _generation == DouyuUtils._accountGeneration;
}

class DouyuApiException implements Exception {
  final String code;
  final int? httpStatus;
  final int? apiCode;
  const DouyuApiException(this.code, {this.httpStatus, this.apiCode});

  String get userMessage {
    final reason = switch ((code, apiCode)) {
      ('play_api', -9) => '斗鱼时间戳校验失败，请检查设备时间',
      ('play_api', -5) => '斗鱼返回房间未开播',
      ('session_expired', _) => '斗鱼登录已过期，游客播放也未成功',
      ('sign_rounds', _) => '斗鱼签名轮数无效',
      ('sign_expired', _) => '斗鱼签名已过期，请检查设备时间',
      ('sign_fields' || 'sign_json', _) => '斗鱼签名响应不完整',
      ('identity_changed', _) => '斗鱼账号状态已变化，请重试',
      ('play_api' || 'sign_api', _) => '斗鱼接口拒绝请求',
      ('qualities_empty', _) => '斗鱼未返回可用清晰度',
      ('stream_unavailable', _) => '斗鱼未返回可播放的直播流',
      ('play_data' || 'play_json', _) => '斗鱼播放响应不完整',
      ('sign_http' || 'play_http', _) => '斗鱼网络请求失败',
      _ => '斗鱼清晰度读取失败',
    };
    final number = httpStatus != null && httpStatus != 0
        ? '/$httpStatus'
        : apiCode != null
        ? '/$apiCode'
        : '';
    return '$reason [$code$number]';
  }

  @override
  String toString() => userMessage;
}
