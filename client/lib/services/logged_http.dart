/// Logging wrapper for package:http top-level helpers.
library;

import "dart:convert";

import "package:http/http.dart" as base;

import "../models/log_models.dart";
import "logger_service.dart";
import 'task_poll_log.dart';

export "package:http/http.dart"
    show
        AbortableRequest,
        BaseRequest,
        ByteStream,
        Client,
        ClientException,
        MultipartFile,
        MultipartRequest,
        Request,
        Response,
        StreamedResponse;

final taskPollLog = TaskPollLog(LoggerService());

Future<base.Response> get(Uri url, {Map<String, String>? headers}) {
  if (TaskPollLog.matches(url)) {
    return taskPollLog.observe(url, () => base.get(url, headers: headers).timeout(const Duration(seconds: 20)));
  }
  return _send("GET", url, () => base.get(url, headers: headers));
}

Future<base.Response> head(Uri url, {Map<String, String>? headers}) =>
    _send("HEAD", url, () => base.head(url, headers: headers));

Future<base.Response> post(
  Uri url, {
  Map<String, String>? headers,
  Object? body,
  Encoding? encoding,
}) =>
    _send(
      "POST",
      url,
      () => base.post(url, headers: headers, body: body, encoding: encoding),
    );

Future<base.Response> put(
  Uri url, {
  Map<String, String>? headers,
  Object? body,
  Encoding? encoding,
}) =>
    _send(
      "PUT",
      url,
      () => base.put(url, headers: headers, body: body, encoding: encoding),
    );

Future<base.Response> patch(
  Uri url, {
  Map<String, String>? headers,
  Object? body,
  Encoding? encoding,
}) =>
    _send(
      "PATCH",
      url,
      () => base.patch(url, headers: headers, body: body, encoding: encoding),
    );

Future<base.Response> delete(
  Uri url, {
  Map<String, String>? headers,
  Object? body,
  Encoding? encoding,
}) =>
    _send(
      "DELETE",
      url,
      () => base.delete(url, headers: headers, body: body, encoding: encoding),
    );

Future<base.StreamedResponse> sendLogged(
  base.Client client,
  base.BaseRequest request, {
  required String label,
  LogVisibility visibility = LogVisibility.personal,
}) => _send(request.method, request.url, () => client.send(request), label: label, visibility: visibility);

/// Logs a multipart (or any self-sending) request around [BaseRequest.send].
Future<base.StreamedResponse> sendMultipart(
  base.BaseRequest request, {
  required String label,
  LogVisibility visibility = LogVisibility.personal,
}) => _send(request.method, request.url, request.send, label: label, visibility: visibility);

Future<T> _send<T extends base.BaseResponse>(
  String method,
  Uri url,
  Future<T> Function() request, {
  String? label,
  LogVisibility visibility = LogVisibility.personal,
}) async {
  final logger = LoggerService();
  final origin = logger.effectiveContext;
  final timer = Stopwatch()..start();
  try {
    final response = await request();
    logger.httpResult(method, url, origin: origin, durationMs: timer.elapsedMilliseconds,
        label: label, visibility: visibility, status: response.statusCode);
    return response;
  } catch (e, stackTrace) {
    logger.httpResult(method, url, origin: origin, durationMs: timer.elapsedMilliseconds,
        label: label, visibility: visibility, error: e, stackTrace: stackTrace);
    rethrow;
  }
}
