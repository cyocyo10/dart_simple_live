import 'package:dio/dio.dart';

import 'core_log.dart';

class CustomInterceptor extends Interceptor {
  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    options.extra["ts"] = DateTime.now().millisecondsSinceEpoch;
    final douyuPhase = _douyuPhase(options);
    if (douyuPhase != null) {
      if (CoreLog.requestLogType != RequestLogType.none) {
        CoreLog.i('[Douyu HTTP] phase=$douyuPhase request=${options.method}');
      }
      super.onRequest(options, handler);
      return;
    }
    if (CoreLog.requestLogType == RequestLogType.all) {
      CoreLog.i('''[HTTP Request] [${options.method}]
Request URL：${options.uri}
Request Query：${options.queryParameters}
Request Data：${options.data}
Request Headers：${options.headers}''');
    } else if (CoreLog.requestLogType == RequestLogType.short) {
      CoreLog.i("[HTTP Request] [${options.method}] ${options.uri}");
    }

    super.onRequest(options, handler);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    var ts = err.requestOptions.extra["ts"];
    if (ts == null) {
      super.onError(err, handler);
      return;
    }
    var time = DateTime.now().millisecondsSinceEpoch - (ts as int);
    final douyuPhase = _douyuPhase(err.requestOptions);
    if (douyuPhase != null) {
      if (CoreLog.requestLogType != RequestLogType.none) {
        CoreLog.e(
          '[Douyu HTTP] phase=$douyuPhase status=${err.response?.statusCode ?? 0} '
          'transport=${err.type.name} time_ms=$time',
          err.stackTrace,
        );
      }
      super.onError(err, handler);
      return;
    }
    if (CoreLog.requestLogType == RequestLogType.all) {
      CoreLog.e('''[HTTP Error] [${err.type}] [Time:${time}ms]
${err.message}

Request Method：${err.requestOptions.method}
Response Code：${err.response?.statusCode}
Request URL：${err.requestOptions.uri}
Request Query：${err.requestOptions.queryParameters}
Request Data：${err.requestOptions.data}
Request Headers：${err.requestOptions.headers}
Response Headers：${err.response?.headers.map}
Response Data：${err.response?.data}''', err.stackTrace);
    } else {
      CoreLog.e(
        "[HTTP Error] [${err.type}] [Time:${time}ms]\n[${err.response?.statusCode}] ${err.requestOptions.uri}",
        err.stackTrace,
      );
    }

    super.onError(err, handler);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    var ts = response.requestOptions.extra["ts"];
    if (ts == null) {
      super.onResponse(response, handler);
      return;
    }
    var time = DateTime.now().millisecondsSinceEpoch - (ts as int);
    final douyuPhase = _douyuPhase(response.requestOptions);
    if (douyuPhase != null) {
      if (CoreLog.requestLogType != RequestLogType.none) {
        final root = response.data;
        final apiCode = root is Map
            ? int.tryParse('${root['error'] ?? root['code']}')
            : null;
        final data = root is Map ? root['data'] : null;
        final rounds = douyuPhase == 'sign' && data is Map
            ? int.tryParse('${data['enc_time']}')
            : null;
        final expiry = douyuPhase == 'sign' && data is Map
            ? int.tryParse('${data['expire_at']}')
            : null;
        CoreLog.i(
          '[Douyu HTTP] phase=$douyuPhase status=${response.statusCode ?? 0} '
          'time_ms=$time'
          '${apiCode == null ? "" : " api_error=$apiCode"}'
          '${rounds == null ? "" : " rounds=$rounds"}'
          '${expiry == null ? "" : " expires_in=${expiry - DateTime.now().millisecondsSinceEpoch ~/ 1000}"}',
        );
      }
      super.onResponse(response, handler);
      return;
    }
    if (CoreLog.requestLogType == RequestLogType.all) {
      CoreLog.i('''[HTTP Response] [time:${time}ms]
Request Method：${response.requestOptions.method}
Request Code：${response.statusCode}
Request URL：${response.requestOptions.uri}
Request Query：${response.requestOptions.queryParameters}
Request Data：${response.requestOptions.data}
Request Headers：${response.requestOptions.headers}
Response Headers：${response.headers.map}
Response Data：${response.data}''');
    } else if (CoreLog.requestLogType == RequestLogType.short) {
      CoreLog.i(
        "[HTTP Response] [time:${time}ms] [${response.statusCode}] ${response.requestOptions.uri}",
      );
    }
    super.onResponse(response, handler);
  }

  // 斗鱼签名和取流响应包含凭据与短期媒体签名，详细模式也不能输出原文。
  static String? _douyuPhase(RequestOptions options) {
    if (options.uri.host.toLowerCase() != 'www.douyu.com') return null;
    final path = options.uri.path;
    if (path == '/wgapi/livenc/liveweb/websec/getEncryption') return 'sign';
    if (path.startsWith('/lapi/live/getH5PlayV1/')) return 'play';
    return null;
  }
}
