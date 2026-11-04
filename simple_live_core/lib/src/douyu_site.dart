import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:simple_live_core/src/common/http_client.dart';
import 'package:simple_live_core/src/common/core_log.dart';
import 'package:simple_live_core/src/danmaku/douyu_danmaku.dart';
import 'package:simple_live_core/src/douyu_utils.dart';
import 'package:simple_live_core/src/interface/live_danmaku.dart';
import 'package:simple_live_core/src/interface/live_site.dart';
import 'package:simple_live_core/src/model/live_anchor_item.dart';
import 'package:simple_live_core/src/model/live_category.dart';
import 'package:simple_live_core/src/model/live_message.dart';
import 'package:simple_live_core/src/model/live_play_url.dart';
import 'package:simple_live_core/src/model/live_room_item.dart';
import 'package:simple_live_core/src/model/live_search_result.dart';
import 'package:simple_live_core/src/model/live_room_detail.dart';
import 'package:simple_live_core/src/model/live_play_quality.dart';
import 'package:simple_live_core/src/model/live_category_result.dart';
import 'package:html_unescape/html_unescape.dart';

class DouyuSite implements LiveSite {
  final Map<String, ({int revision, DateTime at, String reason})> _guestRooms =
      {};
  static const _guestRecoveryLifetime = Duration(minutes: 5);

  bool _useGuest(String roomId, {bool refreshMetadata = false}) {
    final now = DateTime.now();
    _guestRooms.removeWhere(
      (_, entry) =>
          entry.revision != DouyuUtils.accountRevision ||
          now.isBefore(entry.at),
    );
    final entry = _guestRooms[roomId];
    if (refreshMetadata &&
        entry != null &&
        now.difference(entry.at) >= _guestRecoveryLifetime) {
      _guestRooms.remove(roomId);
    }
    return _guestRooms.containsKey(roomId);
  }

  @override
  String id = "douyu";

  @override
  String name = "斗鱼直播";

  @override
  LiveDanmaku getDanmaku() => DouyuDanmaku();

  @override
  Future<List<LiveCategory>> getCategores() async {
    List<LiveCategory> categories = [];
    var result = await HttpClient.instance.getJson(
      "https://m.douyu.com/api/cate/list",
    );
    var cate2Data = result["data"]?["cate2Info"];
    if (cate2Data is! List) return categories;
    var subCateList = cate2Data;
    var cate1Data = result["data"]?["cate1Info"];
    if (cate1Data is! List) return categories;
    for (var item in cate1Data) {
      var cate1Id = item["cate1Id"];
      var cate1Name = item["cate1Name"];
      List<LiveSubCategory> subCategories = [];
      subCateList.where((x) => x["cate1Id"] == cate1Id).forEach((element) {
        subCategories.add(
          LiveSubCategory(
            pic: element["icon"],
            id: element["cate2Id"].toString(),
            parentId: cate1Id.toString(),
            name: element["cate2Name"].toString(),
          ),
        );
      });
      categories.add(
        LiveCategory(
          id: cate1Id.toString(),
          name: cate1Name.toString(),
          children: subCategories,
        ),
      );
    }
    // 根据ID排序
    categories.sort((a, b) => int.parse(a.id).compareTo(int.parse(b.id)));

    return categories;
  }

  @override
  Future<LiveCategoryResult> getCategoryRooms(
    LiveSubCategory category, {
    int page = 1,
  }) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/gapi/rkc/directory/mixList/2_${category.id}/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<List<LivePlayQuality>> getPlayQualites({
    required LiveRoomDetail detail,
  }) async {
    final roomId = detail.roomId;
    final revision = DouyuUtils.accountRevision;
    final alreadyGuest = _useGuest(roomId, refreshMetadata: true);
    final expired = DouyuUtils.isAccountSessionKnownExpired;
    try {
      if (expired && !alreadyGuest) {
        try {
          return await _recoverGuest(roomId, revision, reason: 'expired');
        } on DouyuApiException catch (error) {
          if (error.code == 'identity_changed') rethrow;
          throw DouyuApiException(
            'session_expired',
            httpStatus: error.httpStatus,
            apiCode: error.apiCode,
          );
        }
      }
      final data = await _requestPlayData(
        roomId,
        rate: -1,
        anonymous: alreadyGuest,
      );
      if (alreadyGuest && revision != DouyuUtils.accountRevision) {
        throw const DouyuApiException('identity_changed');
      }
      return _qualities(
        data,
        anonymous: alreadyGuest,
        recoveryReason: alreadyGuest ? _guestRooms[roomId]?.reason : null,
      );
    } on DouyuApiException catch (initial) {
      final recoverable =
          initial.code == 'stream_unavailable' ||
          initial.code == 'qualities_empty' ||
          initial.code == 'sign_api' ||
          (initial.code == 'play_api' && initial.apiCode != -9);
      if (alreadyGuest ||
          expired ||
          !recoverable ||
          !DouyuUtils.hasAccountSession ||
          DouyuUtils.accountRevision != revision) {
        rethrow;
      }
      try {
        return await _recoverGuest(roomId, revision, reason: 'refused');
      } on DouyuApiException catch (error) {
        if (error.code == 'identity_changed') rethrow;
        throw initial;
      }
    }
  }

  Future<List<LivePlayQuality>> _recoverGuest(
    String roomId,
    int revision, {
    required String reason,
  }) async {
    // 独立公开身份仅尝试一次。必须真的有流才启用，不删除/覆盖用户 Cookie。
    final data = await _requestPlayData(
      roomId,
      rate: -1,
      anonymous: true,
      maxAttempts: 1,
    );
    if (_parsePlayUrl(data).isEmpty) {
      throw const DouyuApiException('stream_unavailable');
    }
    if (revision != DouyuUtils.accountRevision) {
      throw const DouyuApiException('identity_changed');
    }
    final qualities = _qualities(data, anonymous: true, recoveryReason: reason);
    _guestRooms[roomId] = (
      revision: revision,
      at: DateTime.now(),
      reason: reason,
    );
    if (_guestRooms.length > 64) _guestRooms.remove(_guestRooms.keys.first);
    CoreLog.w('斗鱼当前房间已使用公开游客流 [guest_recovery]');
    return qualities;
  }

  List<LivePlayQuality> _qualities(
    Map<String, dynamic> playData, {
    required bool anonymous,
    String? recoveryReason,
  }) {
    final qualities = <LivePlayQuality>[];
    String label(String name) => recoveryReason == null ? name : '$name（游客）';
    DouyuPlayData payload(int rate, List<String> cdns) => DouyuPlayData(
      rate,
      cdns,
      anonymous: anonymous,
      recoveryReason: recoveryReason,
      accountRevision: DouyuUtils.accountRevision,
    );
    var cdns = _parseCdnCodes(playData);

    // 如果cdn以scdn开头，将其放到最后
    cdns.sort((a, b) {
      if (a.startsWith("scdn") && !b.startsWith("scdn")) {
        return 1;
      } else if (!a.startsWith("scdn") && b.startsWith("scdn")) {
        return -1;
      }
      return 0;
    });

    var multirates = playData["multirates"];
    if (multirates is List) {
      final rates = <int>{};
      for (var item in multirates.whereType<Map>()) {
        final rate = _asInt(item["rate"]);
        if (rate == null || !rates.add(rate)) continue;
        final name = item["name"]?.toString().trim() ?? "";
        qualities.add(
          LivePlayQuality(
            quality: label(name.isEmpty ? "默认" : name),
            data: payload(rate, cdns),
          ),
        );
      }
    }
    // 平台有时只返回当前流，不返回可切换档位；没有真实流时不能虚构成功。
    if (qualities.isEmpty && _parsePlayUrl(playData).isNotEmpty) {
      qualities.add(
        LivePlayQuality(
          quality: label("默认"),
          data: payload(_asInt(playData["rate"]) ?? -1, cdns),
        ),
      );
    }
    if (qualities.isEmpty) throw const DouyuApiException('qualities_empty');
    return qualities;
  }

  @override
  Future<LivePlayUrl> getPlayUrls({
    required LiveRoomDetail detail,
    required LivePlayQuality quality,
  }) async {
    var data = quality.data as DouyuPlayData;
    final accountRevision = DouyuUtils.accountRevision;
    if (data.accountRevision != null &&
        data.accountRevision != accountRevision) {
      throw const DouyuApiException('identity_changed');
    }
    final anonymous = data.accountRevision == null
        ? _useGuest(detail.roomId)
        : data.anonymous;
    final headers = DouyuUtils.playbackHeaders(
      detail.roomId,
      anonymous: anonymous,
    );

    List<String> urls = [];
    DouyuApiException? lastError;
    for (var item in data.cdns) {
      try {
        final playData = await _requestPlayData(
          detail.roomId,
          rate: data.rate,
          cdn: item,
          anonymous: anonymous,
        );
        final url = _parsePlayUrl(playData);
        if (url.isEmpty) throw const DouyuApiException('stream_unavailable');
        if (!urls.contains(url)) urls.add(url);
      } on DouyuApiException catch (error) {
        lastError = error;
      }
      if (accountRevision != DouyuUtils.accountRevision) {
        throw const DouyuApiException('identity_changed');
      }
    }
    if (urls.isEmpty && lastError != null) throw lastError;
    // 播放请求头补齐 Referer/Origin/UA/DID Cookie，避免 CDN 403
    return LivePlayUrl(urls: urls, headers: headers);
  }

  Future<String> getPlayUrl(String roomId, int rate, String cdn) async {
    try {
      var playData = await _requestPlayData(
        roomId,
        rate: rate,
        cdn: cdn,
        anonymous: _useGuest(roomId),
      );
      return _parsePlayUrl(playData);
    } catch (_) {
      return "";
    }
  }

  /// 请求 getH5PlayV1 取流接口。斗鱼 H5 流地址带 wsAuth 短签名(5 分钟)，
  /// 失败重试时强制刷新加密描述符重新签名。
  Future<Map<String, dynamic>> _requestPlayData(
    String roomId, {
    int rate = -1,
    String cdn = "",
    bool anonymous = false,
    int maxAttempts = 2,
  }) async {
    DouyuApiException? lastError;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        final request = await DouyuUtils.buildSignedRequest(
          roomId: roomId,
          rate: rate,
          cdn: cdn,
          forceRefresh: attempt > 0,
          anonymous: anonymous,
        );
        final response = await HttpClient.instance.postJson(
          "https://www.douyu.com/lapi/live/getH5PlayV1/$roomId",
          data: request.data,
          header: request.headers,
          formUrlEncoded: true,
        );
        if (!request.isCurrent) {
          throw const DouyuApiException('identity_changed');
        }
        final result = DouyuUtils.decodeResponse(response, phase: 'play');
        final errorCode = _asInt(result["error"] ?? result["code"]);
        if (errorCode == null) throw const DouyuApiException('play_data');
        if (errorCode != 0) {
          throw DouyuApiException('play_api', apiCode: errorCode);
        }
        final data = result["data"];
        if (data is! Map) throw const DouyuApiException('play_data');
        if (_asInt(data['streamStatus']) == 0) {
          throw const DouyuApiException('stream_unavailable');
        }
        return Map<String, dynamic>.from(data);
      } catch (error) {
        lastError = DouyuUtils.requestFailure(error, phase: 'play');
      }
    }
    throw lastError!;
  }

  static int? _asInt(dynamic value) {
    if (value is num) {
      return value.isFinite && value == value.roundToDouble()
          ? value.toInt()
          : null;
    }
    return int.tryParse(value?.toString() ?? '');
  }

  static List<String> _parseCdnCodes(Map<String, dynamic> data) {
    var result = <String>[];
    var cdnsWithName = data["cdnsWithName"];
    if (cdnsWithName is List) {
      for (var item in cdnsWithName.whereType<Map>()) {
        var code = item["cdn"]?.toString().trim() ?? "";
        if (code.isNotEmpty && !result.contains(code)) {
          result.add(code);
        }
      }
    }
    var current = data["rtmp_cdn"]?.toString().trim() ?? "";
    if (current.isNotEmpty && !result.contains(current)) {
      result.insert(0, current);
    }
    if (result.isEmpty) {
      result.add("");
    }
    return result;
  }

  /// 解析播放地址。rtmp_live 可能是完整签名地址或相对路径(需与 rtmp_url/flv_url 拼接)，
  /// 裸 CDN 目录不是合法播放输入，必须拦截。
  static String _parsePlayUrl(Map<String, dynamic> data) {
    var unescape = HtmlUnescape();
    String decode(dynamic value) =>
        unescape.convert(value?.toString().trim() ?? "");

    var live = decode(data["rtmp_live"]);
    if (_isPlayableUrl(live)) return live;

    for (var baseKey in const ["rtmp_url", "flv_url"]) {
      var base = decode(data[baseKey]);
      if (base.isEmpty || live.isEmpty) continue;
      var combined =
          "${base.replaceFirst(RegExp(r'/+$'), '')}/${live.replaceFirst(RegExp(r'^/+'), '')}";
      if (_isPlayableUrl(combined)) return combined;
    }

    for (var key in const ["player_1", "stream_url", "url"]) {
      var value = decode(data[key]);
      if (_isPlayableUrl(value)) return value;
    }

    var flvUrl = decode(data["flv_url"]);
    if (_isDirectMediaUrl(flvUrl)) return flvUrl;
    return "";
  }

  static bool _isPlayableUrl(String value) {
    if (value.isEmpty) return false;
    var uri = Uri.tryParse(value);
    return uri != null &&
        uri.host.isNotEmpty &&
        const {"http", "https", "rtmp"}.contains(uri.scheme);
  }

  static bool _isDirectMediaUrl(String value) {
    if (!_isPlayableUrl(value)) return false;
    var path = Uri.parse(value).path.toLowerCase();
    return path.endsWith(".flv") ||
        path.endsWith(".m3u8") ||
        path.endsWith(".mp4");
  }

  @override
  Future<LiveCategoryResult> getRecommendRooms({int page = 1}) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/weblist/apinc/allpage/6/$page",
      queryParameters: {},
    );

    var items = <LiveRoomItem>[];
    for (var item in result['data']['rl']) {
      if (item["type"] != 1) {
        continue;
      }
      var roomItem = LiveRoomItem(
        cover: item['rs16'].toString(),
        online: item['ol'],
        roomId: item['rid'].toString(),
        title: item['rn'].toString(),
        userName: item['nn'].toString(),
      );
      items.add(roomItem);
    }
    var hasMore = page < result['data']['pgcnt'];
    return LiveCategoryResult(hasMore: hasMore, items: items);
  }

  @override
  Future<LiveRoomDetail> getRoomDetail({required String roomId}) async {
    Map roomInfo = await _getRoomInfo(roomId);

    Map h5RoomInfo = await HttpClient.instance.getJson(
      "https://www.douyu.com/swf_api/h5room/$roomId",
      queryParameters: {},
      header: {
        'referer': 'https://www.douyu.com/$roomId',
        'user-agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.43',
      },
    );
    String? showTime = h5RoomInfo["data"]?["show_time"]?.toString();

    if (showTime != null && showTime.isNotEmpty) {
      try {
        int startTimeStamp = int.parse(showTime);
        int currentTimeStamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        int durationInSeconds = currentTimeStamp - startTimeStamp;

        int hours = durationInSeconds ~/ 3600;
        int minutes = (durationInSeconds % 3600) ~/ 60;
        int seconds = durationInSeconds % 60;

        String formattedDuration =
            '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
        print('斗鱼直播间 $roomId 开播时长: $formattedDuration');
      } catch (e) {
        print('计算开播时长出错: $e');
      }
    }

    return LiveRoomDetail(
      cover: roomInfo["room_pic"].toString(),
      online: int.tryParse(roomInfo["room_biz_all"]["hot"].toString()) ?? 0,
      roomId: roomInfo["room_id"].toString(),
      title: roomInfo["room_name"].toString(),
      userName: roomInfo["owner_name"].toString(),
      userAvatar: roomInfo["owner_avatar"].toString(),
      introduction: roomInfo["show_details"].toString(),
      notice: "",
      status: roomInfo["show_status"] == 1 && roomInfo["videoLoop"] != 1,
      danmakuData: roomInfo["room_id"].toString(),
      data: roomInfo["room_id"].toString(),
      url: "https://www.douyu.com/$roomId",
      isRecord: roomInfo["videoLoop"] == 1,
      showTime: showTime,
    );
  }

  @override
  Future<LiveSearchRoomResult> searchRooms(
    String keyword, {
    int page = 1,
  }) async {
    var did = generateRandomString(32);
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchShow",
      queryParameters: {"kw": keyword, "page": page, "pageSize": 20},
      header: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.51',
        'referer': 'https://www.douyu.com/search/',
        'Cookie': 'dy_did=$did;acf_did=$did',
      },
    );
    if (result['error'] != 0) {
      throw Exception(result['msg']);
    }
    var items = <LiveRoomItem>[];
    for (var item in result["data"]["relateShow"]) {
      var roomItem = LiveRoomItem(
        roomId: item["rid"].toString(),
        title: item["roomName"].toString(),
        cover: item["roomSrc"].toString(),
        userName: item["nickName"].toString(),
        online: parseHotNum(item["hot"].toString()),
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["relateShow"].isNotEmpty;
    return LiveSearchRoomResult(hasMore: hasMore, items: items);
  }

  Future<Map> _getRoomInfo(String roomId) async {
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/betard/$roomId",
      queryParameters: {},
      header: {
        'referer': 'https://www.douyu.com/$roomId',
        'user-agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.43',
      },
    );
    Map roomInfo;
    if (result is String) {
      var decoded = json.decode(result);
      var room = decoded["room"];
      if (room is! Map) throw Exception("房间数据未找到");
      roomInfo = room;
    } else {
      var room = result["room"];
      if (room is! Map) throw Exception("房间数据未找到");
      roomInfo = room;
    }
    return roomInfo;
  }

  //生成指定长度的16进制随机字符串
  String generateRandomString(int length) {
    var random = Random.secure();
    var values = List<int>.generate(length, (i) => random.nextInt(16));
    StringBuffer stringBuffer = StringBuffer();
    for (var item in values) {
      stringBuffer.write(item.toRadixString(16));
    }
    return stringBuffer.toString();
  }

  @override
  Future<LiveSearchAnchorResult> searchAnchors(
    String keyword, {
    int page = 1,
  }) async {
    var did = generateRandomString(32);
    var result = await HttpClient.instance.getJson(
      "https://www.douyu.com/japi/search/api/searchUser",
      queryParameters: {
        "kw": keyword,
        "page": page,
        "pageSize": 20,
        "filterType": 1,
      },
      header: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.51',
        'referer': 'https://www.douyu.com/search/',
        'Cookie': 'dy_did=$did;acf_did=$did',
      },
    );

    var items = <LiveAnchorItem>[];
    for (var item in result["data"]["relateUser"]) {
      var liveStatus =
          (int.tryParse(item["anchorInfo"]["isLive"].toString()) ?? 0) == 1;
      var roomType =
          (int.tryParse(item["anchorInfo"]["roomType"].toString()) ?? 0);
      var roomItem = LiveAnchorItem(
        roomId: item["anchorInfo"]["rid"].toString(),
        avatar: item["anchorInfo"]["avatar"].toString(),
        userName: item["anchorInfo"]["nickName"].toString(),
        liveStatus: liveStatus && roomType == 0,
      );
      items.add(roomItem);
    }
    var hasMore = result["data"]["relateUser"].isNotEmpty;
    return LiveSearchAnchorResult(hasMore: hasMore, items: items);
  }

  @override
  Future<bool> getLiveStatus({required String roomId}) async {
    var roomInfo = await _getRoomInfo(roomId);
    return roomInfo["show_status"] == 1 && roomInfo["videoLoop"] != 1;
  }

  @override
  Future<int> getLiveStatusDetail({required String roomId}) async {
    var roomInfo = await _getRoomInfo(roomId);
    if (roomInfo["show_status"] == 1) {
      return roomInfo["videoLoop"] == 1 ? 3 : 2; // 回放 or 直播
    }
    return 1; // 未开播
  }

  int parseHotNum(String hn) {
    try {
      var num = double.parse(hn.replaceAll("万", ""));
      if (hn.contains("万")) {
        num *= 10000;
      }
      return num.round();
    } catch (_) {
      return -999;
    }
  }

  @override
  Future<List<LiveSuperChatMessage>> getSuperChatMessage({
    required String roomId,
  }) {
    //尚不支持
    return Future.value([]);
  }
}

class DouyuPlayData {
  final int rate;
  final List<String> cdns;
  final bool anonymous;
  final String? recoveryReason;
  final int? accountRevision;
  DouyuPlayData(
    this.rate,
    this.cdns, {
    this.anonymous = false,
    this.recoveryReason,
    this.accountRevision,
  });
}
