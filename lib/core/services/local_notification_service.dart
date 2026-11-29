import 'dart:convert';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import '../../features/task_board/data/models/task_model.dart';

/// Nhắc hẹn giờ cục bộ cho task, cô lập chặt theo từng dự án: mỗi dự án có
/// 1 "sổ lịch" riêng trong SharedPreferences, không đụng tới lịch của dự án khác.
///
/// Khác hoàn toàn với [InAppNotificationService] — đó chỉ là toast hiện khi
/// app đang mở lúc có socket event, không liên quan tới nhắc hẹn giờ ở đây.
class LocalNotificationService {
  static final LocalNotificationService _instance =
      LocalNotificationService._internal();
  factory LocalNotificationService() => _instance;
  LocalNotificationService._internal();

  final _plugin = FlutterLocalNotificationsPlugin();
  late final tz.Location _vn;
  bool _initialized = false;

  /// Set bởi teamwork.dart (nơi có `ref`) — gọi khi user bấm vào thông báo.
  void Function(String projectId, String taskId)? onTap;

  Map<String, String>? _pendingLaunchPayload;
  bool _coldStartHandled = false;

  static const _channelId = 'task_reminders';
  static const _channelName = 'Nhắc việc';
  static const _channelDesc = 'Thông báo nhắc hạn công việc theo từng dự án';
  static const _prefsPrefix = 'notif_project_';
  static const _dailySummarySentinel = '_project_';

  Future<void> init() async {
    if (_initialized) return;
    tz_data.initializeTimeZones();
    _vn = tz.getLocation('Asia/Ho_Chi_Minh');
    tz.setLocalLocation(_vn);

    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosInit = DarwinInitializationSettings();
    const settings = InitializationSettings(
      android: androidInit,
      iOS: iosInit,
      macOS: iosInit,
    );

    await _plugin.initialize(
      settings: settings,
      onDidReceiveNotificationResponse: _onResponse,
    );

    // Tạo channel ngay khi khởi động (không đợi tới lần đầu lên lịch/hiển thị
    // notification) — để `dumpsys notification` thấy channel tồn tại ngay cả
    // khi user chưa có task nào có hạn, và để notification tức thời (socket
    // event) có channel sẵn sàng dùng.
    await _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(const AndroidNotificationChannel(
          _channelId,
          _channelName,
          description: _channelDesc,
          importance: Importance.max,
        ));

    // App bị kill hoàn toàn rồi mở lại bằng cách bấm vào thông báo.
    final launchDetails = await _plugin.getNotificationAppLaunchDetails();
    if (launchDetails?.didNotificationLaunchApp == true) {
      final payload = launchDetails!.notificationResponse?.payload;
      if (payload != null) _pendingLaunchPayload = _decodePayload(payload);
    }

    _initialized = true;
  }

  void _onResponse(NotificationResponse response) {
    final payload = response.payload;
    if (payload == null) return;
    final data = _decodePayload(payload);
    if (data == null) return;
    onTap?.call(data['projectId']!, data['taskId']!);
  }

  Map<String, String>? _decodePayload(String raw) {
    try {
      final data = jsonDecode(raw);
      if (data is Map && data['projectId'] is String && data['taskId'] is String) {
        return {
          'projectId': data['projectId'] as String,
          'taskId': data['taskId'] as String,
        };
      }
    } catch (_) {
      // Payload hỏng/không đúng định dạng — bỏ qua, không điều hướng.
    }
    return null;
  }

  /// Gọi 1 lần sau khi đã `authenticated` và router sẵn sàng, để xử lý
  /// trường hợp app bị kill hoàn toàn và được mở lại từ thông báo.
  void consumePendingLaunch() {
    if (_coldStartHandled) return;
    _coldStartHandled = true;
    final payload = _pendingLaunchPayload;
    if (payload == null) return;
    onTap?.call(payload['projectId']!, payload['taskId']!);
  }

  Future<bool?> requestPermission() async {
    return await _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.requestNotificationsPermission();
  }

  int _instantIdCounter = 0;

  /// Hiển thị NGAY 1 notification ra thanh trạng thái khi có sự kiện real-time
  /// từ Socket.IO (giao việc, thêm vào dự án, bình luận...) — khác với
  /// [syncProjectNotifications] vốn chỉ HẸN GIỜ cho tương lai theo hạn task.
  /// Chạy được cả khi app đang nền (socket vẫn giữ kết nối), nhưng KHÔNG hiện
  /// nếu app/tiến trình đã bị hệ điều hành tắt hẳn — trường hợp đó cần server
  /// push (FCM), nằm ngoài phạm vi notification cục bộ này.
  Future<void> showInstantNotification({
    required String title,
    required String body,
    String? projectId,
    String? taskId,
  }) async {
    try {
      await init();
      final payload = jsonEncode({
        'projectId': projectId ?? '',
        'taskId': taskId ?? '',
      });
      final id = _stableHash(
        'instant:${DateTime.now().microsecondsSinceEpoch}:${_instantIdCounter++}',
      );
      await _plugin.show(
        id: id,
        title: title,
        body: body,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            _channelId,
            _channelName,
            channelDescription: _channelDesc,
            importance: Importance.max,
            priority: Priority.high,
          ),
        ),
        payload: payload,
      );
    } catch (_) {
      // Best-effort: lỗi hiển thị notification không được phép làm hỏng xử lý socket event.
    }
  }

  // ── Hash ổn định 32-bit dương, KHÔNG dùng Object.hashCode (không đảm bảo
  // ổn định xuyên suốt các lần chạy/nền tảng) — tự viết FNV-1a trên UTF-8 bytes. ──
  static int _stableHash(String key) {
    const fnvPrime = 0x01000193;
    var hash = 0x811c9dc5;
    for (final byte in utf8.encode(key)) {
      hash ^= byte;
      hash = (hash * fnvPrime) & 0xFFFFFFFF;
    }
    return hash & 0x7FFFFFFF;
  }

  static int _idFor(String projectId, String taskId, String reminderType) =>
      _stableHash('$projectId:$taskId:$reminderType');

  bool _isRelevant(TaskModel task, String currentUserId) {
    if (task.status == 'done') return false;
    final assigneeId = task.assignee?.id;
    if (assigneeId != null) return assigneeId == currentUserId;
    return task.createdById == currentUserId;
  }

  // Mốc "quá hạn thật" (effectiveDeadline) — khớp đúng quy ước múi giờ VN
  // (UTC+7) đã dùng ở backend (task-overdue.util.ts): task chỉ có ngày thì
  // deadline thật là 00:00 giờ VN của NGÀY HÔM SAU; task có giờ thì là chính
  // thời điểm đó.
  tz.TZDateTime? _effectiveDeadline(TaskModel task) {
    final due = task.dueDate;
    final dayKey = task.dueDayKey;
    if (due == null || dayKey == null) return null;
    if (task.dueHasTime) return tz.TZDateTime.from(due, _vn);
    return tz.TZDateTime(_vn, dayKey.year, dayKey.month, dayKey.day)
        .add(const Duration(days: 1));
  }

  Future<void> syncProjectNotifications({
    required String projectId,
    required String projectName,
    required List<TaskModel> tasks,
    required String currentUserId,
  }) async {
    try {
      await init();
      final now = tz.TZDateTime.now(_vn);
      final relevant = tasks.where((t) => _isRelevant(t, currentUserId)).toList();

      final desired = <String, _PlannedReminder>{};

      void addIfFuture(
        String taskId,
        String type,
        tz.TZDateTime? when,
        String title,
        String body,
      ) {
        if (when == null || !when.isAfter(now)) return;
        final key = '$projectId:$taskId:$type';
        desired[key] = _PlannedReminder(
          id: _idFor(projectId, taskId, type),
          when: when,
          title: title,
          body: body,
        );
      }

      for (final task in relevant) {
        final deadline = _effectiveDeadline(task);
        final dayKey = task.dueDayKey;
        if (deadline == null || dayKey == null) continue;

        addIfFuture(
          task.id,
          'remind_24h',
          deadline.subtract(const Duration(hours: 24)),
          '[$projectName] Sắp đến hạn',
          '"${task.title}" sẽ đến hạn trong 24 giờ tới',
        );
        addIfFuture(
          task.id,
          'remind_2h',
          deadline.subtract(const Duration(hours: 2)),
          '[$projectName] Gấp: sắp đến hạn',
          '"${task.title}" sẽ đến hạn trong 2 giờ tới',
        );
        // 08:30 sáng ngày hôm SAU dueDate (dùng ngày của dueDate — dayKey —
        // chứ không dùng ngày của deadline, vì 2 cái chỉ trùng nhau khi
        // dueHasTime=false; với task có giờ, dùng ngày của deadline sẽ bắn
        // cảnh báo quá hạn TRƯỚC khi task thực sự quá hạn).
        addIfFuture(
          task.id,
          'overdue',
          tz.TZDateTime(_vn, dayKey.year, dayKey.month, dayKey.day + 1, 8, 30),
          '[$projectName] Quá hạn',
          '"${task.title}" đã quá hạn, hãy kiểm tra ngay',
        );
      }

      // Nhắc đầu ngày theo project: 1 thông báo tổng hợp duy nhất lúc 08:00,
      // chỉ nếu còn ở tương lai (nếu 08:00 hôm nay đã qua thì bỏ qua, không bắn bù).
      final today = DateTime.utc(now.year, now.month, now.day);
      final dueTodayCount = relevant.where((t) {
        final key = t.dueDayKey;
        return key != null &&
            key.year == today.year &&
            key.month == today.month &&
            key.day == today.day;
      }).length;
      if (dueTodayCount > 0) {
        addIfFuture(
          _dailySummarySentinel,
          'daily_summary',
          tz.TZDateTime(_vn, now.year, now.month, now.day, 8, 0),
          '[$projectName] Hôm nay bạn có $dueTodayCount công việc đến hạn',
          'Mở ứng dụng để xem chi tiết',
        );
      }

      await _applyDiff(projectId, desired);
    } catch (_) {
      // Best-effort: lỗi lên lịch thông báo không được phép làm hỏng luồng tải task chính.
    }
  }

  Future<void> _applyDiff(
    String projectId,
    Map<String, _PlannedReminder> desired,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final prefsKey = '$_prefsPrefix$projectId';
    final oldRaw = prefs.getString(prefsKey);
    final oldMap = oldRaw != null
        ? Map<String, dynamic>.from(jsonDecode(oldRaw) as Map)
        : <String, dynamic>{};

    final newMap = <String, dynamic>{};

    for (final entry in desired.entries) {
      final reminderKey = entry.key;
      final planned = entry.value;
      final signature = '${planned.when.toIso8601String()}|${planned.title}|${planned.body}';
      final old = oldMap[reminderKey] as Map?;
      final unchanged = old != null && old['sig'] == signature;
      newMap[reminderKey] = {'id': planned.id, 'sig': signature};
      // Không đổi gì so với lần sync trước → bỏ qua hoàn toàn, không gọi lại
      // plugin (đây là chỗ chống spam khi tải lại màn hình nhiều lần).
      if (unchanged) continue;

      final parts = reminderKey.split(':');
      final taskId = parts[1] == _dailySummarySentinel ? '' : parts[1];
      final payload = jsonEncode({'projectId': projectId, 'taskId': taskId});

      await _plugin.cancel(id: planned.id);
      await _plugin.zonedSchedule(
        id: planned.id,
        scheduledDate: planned.when,
        title: planned.title,
        body: planned.body,
        payload: payload,
        androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            _channelId,
            _channelName,
            channelDescription: _channelDesc,
            importance: Importance.high,
            priority: Priority.high,
          ),
        ),
      );
    }

    for (final oldKey in oldMap.keys) {
      if (!newMap.containsKey(oldKey)) {
        final id = (oldMap[oldKey] as Map)['id'] as int;
        await _plugin.cancel(id: id);
      }
    }

    await prefs.setString(prefsKey, jsonEncode(newMap));
  }

  /// Xóa sạch toàn bộ lịch của riêng 1 dự án (project bị xóa, hoặc user rời/bị xóa khỏi dự án).
  Future<void> cancelProjectNotifications(String projectId) async {
    final prefs = await SharedPreferences.getInstance();
    final prefsKey = '$_prefsPrefix$projectId';
    final raw = prefs.getString(prefsKey);
    if (raw != null) {
      final map = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      for (final v in map.values) {
        await _plugin.cancel(id: (v as Map)['id'] as int);
      }
    }
    await prefs.remove(prefsKey);
  }

  /// Đăng xuất: hủy mọi lịch + xóa sạch bộ nhớ tạm, tránh báo nhầm sang tài khoản khác.
  Future<void> cancelAll() async {
    await _plugin.cancelAll();
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys().where((k) => k.startsWith(_prefsPrefix)).toList()) {
      await prefs.remove(key);
    }
  }
}

class _PlannedReminder {
  final int id;
  final tz.TZDateTime when;
  final String title;
  final String body;
  const _PlannedReminder({
    required this.id,
    required this.when,
    required this.title,
    required this.body,
  });
}
