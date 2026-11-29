import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../config/app_config.dart';
import '../services/session_service.dart';

/// Trích thông điệp lỗi an toàn kiểu từ [DioException], dùng chung cho mọi
/// repository — server có thể trả lỗi dạng Map ({message: ...}), String (lỗi
/// proxy/502 dạng text) hoặc null (mất kết nối/timeout); truy cập
/// `data['message']` trực tiếp trên String/null sẽ crash runtime
/// (NoSuchMethodError) ngay trong khối catch, khiến một request thực ra ĐÃ
/// ghi DB thành công hiện ra như lỗi khó hiểu cho người dùng.
/// Luôn log chi tiết statusCode/type/data ra console — không bao giờ nuốt lỗi.
String dioErrorMessage(DioException e, String fallback) {
  final data = e.response?.data;
  final statusCode = e.response?.statusCode;
  debugPrint(
    '[Dio] $fallback — statusCode=$statusCode type=${e.type.name} data=$data',
  );
  debugPrint('$e\n${e.stackTrace}');

  if (data is Map) {
    final message = data['message'];
    if (message is List && message.isNotEmpty) return message.join('\n');
    if (message != null) return message.toString();
  } else if (data is String && data.trim().isNotEmpty) {
    return data;
  }
  if (statusCode != null) return '$fallback (HTTP $statusCode)';
  return '$fallback (${e.type.name})';
}

class ApiClient {
  static final ApiClient _instance = ApiClient._internal();
  late Dio dio;
  final SessionService _session = SessionService();
  static void Function()? onUnauthorized;

  factory ApiClient() {
    return _instance;
  }

  ApiClient._internal() {
    dio = Dio(
      BaseOptions(
        baseUrl: AppConfig.baseUrl,
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 30),
      ),
    );

    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          final token = await _session.getToken();
          if (token != null) {
            options.headers['Authorization'] = 'Bearer $token';
          }
          return handler.next(options);
        },
        // ValidationPipe trả message dạng mảng — gộp thành chuỗi cho UI.
        onError: (error, handler) async {
          if (error.response?.statusCode == 401) {
            await _session.clearAll();
            onUnauthorized?.call();
          }
          final data = error.response?.data;
          if (data is Map && data['message'] is List) {
            data['message'] = (data['message'] as List).join('\n');
          }
          return handler.next(error);
        },
      ),
    );
  }
}
