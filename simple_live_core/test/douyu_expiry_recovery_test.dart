import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:simple_live_core/src/common/core_log.dart';
import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/douyu_site.dart';
import 'package:simple_live_core/src/douyu_utils.dart';
import 'package:simple_live_core/src/model/live_room_detail.dart';
import 'package:test/test.dart';

const _did = '0123456789abcdef0123456789abcdef';
const _saved = 'dy_auth=fixture-expired-web-session; dy_did=$_did';
Map<String, dynamic> _descriptor() => {
  'error': 0,
  'data': {
    'key': 'fixture-key',
    'rand_str': 'fixture-seed',
    'enc_data': 'fixture-data',
    'enc_time': 1,
    'is_special': 1,
    'expire_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 600,
  },
};
Map<String, dynamic> _success({bool withStream = true}) => {
  'error': 0,
  'data': {
    'streamStatus': 1,
    'rate': 2,
    'multirates': [
      {'name': '高清', 'rate': 2},
    ],
    'cdnsWithName': [
      {'cdn': 'fixture-cdn'},
    ],
    if (withStream) 'rtmp_url': 'https://cdn.example.test/live',
    if (withStream) 'rtmp_live': 'fixture.flv',
  },
};
Map<String, dynamic> _refused() => {
  'error': -5,
  'msg': 'fixture-refused',
  'data': {},
};
LiveRoomDetail _room([String id = '63136']) => LiveRoomDetail(
  roomId: id,
  title: '',
  cover: '',
  userName: '',
  userAvatar: '',
  online: 0,
  status: true,
  url: '',
);
String _jwt(int exp) =>
    'e30.${base64Url.encode(utf8.encode(jsonEncode({'exp': exp}))).replaceAll('=', '')}.fixture';
bool _logged(RequestOptions request) => RegExp(
  r'(?:dy_auth|acf_auth|acf_jwt_token)=',
).hasMatch(request.headers['cookie'].toString());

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
          onRequest: (request, handler) async => handler.resolve(
            Response(
              requestOptions: request,
              statusCode: 200,
              data: await response(request),
            ),
          ),
        ),
      );
  }

  test('失效登录被拒后公开游客流恢复，保留Cookie且不伪装账号画质', () async {
    var loginPosts = 0;
    var guestPosts = 0;
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      if (_logged(request)) {
        loginPosts++;
        return _refused();
      }
      guestPosts++;
      return _success();
    });
    DouyuUtils.accountCookie = _saved;
    final site = DouyuSite();
    final qualities = await site.getPlayQualites(detail: _room());
    expect(qualities.single.quality, contains('游客'));
    expect(DouyuUtils.accountCookie, _saved);
    expect(loginPosts, 2);
    expect(guestPosts, 1);
    final urls = await site.getPlayUrls(
      detail: _room(),
      quality: qualities.single,
    );
    expect(urls.urls, ['https://cdn.example.test/live/fixture.flv']);
    expect(
      urls.headers?['cookie'],
      isNot(contains('fixture-expired-web-session')),
    );
    expect(loginPosts, 2);
    expect(guestPosts, 2);
  });

  test('明确过期JWT直接使用公开身份，不把过期凭据送去签名或取流', () async {
    var requests = 0;
    DouyuUtils.accountCookie =
        'acf_auth=${_jwt(DateTime.now().millisecondsSinceEpoch ~/ 1000 - 1)}; dy_did=$_did';
    final saved = DouyuUtils.accountCookie;
    mock((request) {
      requests++;
      expect(_logged(request), isFalse);
      return request.uri.path.endsWith('/getEncryption')
          ? _descriptor()
          : _success();
    });
    final qualities = await DouyuSite().getPlayQualites(detail: _room());
    expect(qualities.single.quality, contains('游客'));
    expect(DouyuUtils.accountCookie, saved);
    expect(requests, 2);
  });

  test('公开链路也失败时只试一次，不把停播或失败当恢复', () async {
    var guestPosts = 0;
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      if (!_logged(request)) guestPosts++;
      return _refused();
    });
    DouyuUtils.accountCookie = _saved;
    await expectLater(
      DouyuSite().getPlayQualites(detail: _room()),
      throwsA(anything),
    );
    expect(guestPosts, 1);
    expect(DouyuUtils.accountCookie, _saved);
  });

  test('游客只有列表没有媒体流时不宣布恢复', () async {
    var guestPosts = 0;
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      if (_logged(request)) return _refused();
      guestPosts++;
      return _success(withStream: false);
    });
    DouyuUtils.accountCookie = _saved;
    await expectLater(
      DouyuSite().getPlayQualites(detail: _room()),
      throwsA(anything),
    );
    expect(guestPosts, 1);
    expect(DouyuUtils.accountCookie, _saved);
  });

  test('游客恢复只影响当前房间，其他房间仍先用已保存登录', () async {
    final posts = <({String room, bool logged})>[];
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      posts.add((
        room: request.uri.path.split('/').last,
        logged: _logged(request),
      ));
      return _logged(request) ? _refused() : _success();
    });
    DouyuUtils.accountCookie = _saved;
    final site = DouyuSite();
    await site.getPlayQualites(detail: _room());
    await site.getPlayQualites(detail: _room());
    expect(posts.last.logged, isFalse);
    expect(posts.where((x) => x.logged).length, 2);
    await site.getPlayQualites(detail: _room('252140'));
    expect(posts.firstWhere((x) => x.room == '252140').logged, isTrue);
    expect(DouyuUtils.accountCookie, _saved);
  });

  test('用户重新登录后自动恢复账号链路，不继续沿用游客状态', () async {
    final posts = <String>[];
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      final cookie = request.headers['cookie'].toString();
      posts.add(cookie);
      return cookie.contains('fixture-expired-web-session')
          ? _refused()
          : _success();
    });
    DouyuUtils.accountCookie = _saved;
    final site = DouyuSite();
    final guest = await site.getPlayQualites(detail: _room());
    expect(guest.single.quality, contains('游客'));
    DouyuUtils.accountCookie = 'dy_auth=fixture-new-session; dy_did=$_did';
    final account = await site.getPlayQualites(detail: _room());
    expect(account.single.quality, isNot(contains('游客')));
    expect(posts.last, contains('fixture-new-session'));
    final urls = await site.getPlayUrls(
      detail: _room(),
      quality: account.single,
    );
    expect(urls.headers?['cookie'], contains('fixture-new-session'));
  });

  test('换账号时迟到的游客恢复不得生效', () async {
    final started = Completer<void>();
    final delayed = Completer<Map<String, dynamic>>();
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      if (_logged(request)) return _refused();
      started.complete();
      return delayed.future;
    });
    DouyuUtils.accountCookie = _saved;
    final pending = DouyuSite().getPlayQualites(detail: _room());
    final check = expectLater(pending, throwsA(anything));
    await started.future;
    DouyuUtils.accountCookie = 'dy_auth=fixture-new-session; dy_did=$_did';
    delayed.complete(_success());
    await check;
    expect(DouyuUtils.accountCookie, contains('fixture-new-session'));
  });

  test('签名接口明确拒绝保存登录时也允许一次公开恢复', () async {
    var guestSigns = 0;
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) {
        if (_logged(request)) {
          return {'error': 1, 'msg': 'fixture-session-refused'};
        }
        guestSigns++;
        return _descriptor();
      }
      expect(_logged(request), isFalse);
      return _success();
    });
    DouyuUtils.accountCookie = _saved;
    final quality = (await DouyuSite().getPlayQualites(detail: _room())).single;
    expect(quality.quality, contains('游客'));
    expect(guestSigns, 1);
    expect(DouyuUtils.accountCookie, _saved);
  });

  test('游客续取流途中重新登录不得把旧游客模式带给新账号', () async {
    final started = Completer<void>();
    final delayed = Completer<Map<String, dynamic>>();
    var guestPosts = 0;
    mock((request) {
      if (request.uri.path.endsWith('/getEncryption')) return _descriptor();
      if (_logged(request)) return _refused();
      guestPosts++;
      if (guestPosts == 2) {
        started.complete();
        return delayed.future;
      }
      return _success();
    });
    DouyuUtils.accountCookie = _saved;
    final site = DouyuSite();
    await site.getPlayQualites(detail: _room());
    final pending = site.getPlayQualites(detail: _room());
    final check = expectLater(pending, throwsA(anything));
    await started.future;
    DouyuUtils.accountCookie = 'dy_auth=fixture-new-session; dy_did=$_did';
    delayed.complete(_success());
    await check;
    expect(DouyuUtils.accountCookie, contains('fixture-new-session'));
  });
}
