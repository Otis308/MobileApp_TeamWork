import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import '../data/models/task_comment_model.dart';
import '../data/models/task_model.dart';
import '../data/task_repository.dart';
import '../../../core/providers/core_providers.dart';
import '../../../core/services/local_notification_service.dart';
import '../../../core/services/session_service.dart';
import '../../../core/services/websocket_service.dart';

final taskRepositoryProvider = Provider((ref) => TaskRepository());

class KanbanTarget {
  final String projectId;
  final String projectName;
  const KanbanTarget({this.projectId = '', this.projectName = 'Dự án'});
}

final kanbanTargetProvider =
    StateProvider<KanbanTarget>((ref) => const KanbanTarget());

const kanbanStatuses = ['todo', 'doing', 'done'];

class TaskFilter {
  final String? assigneeId;
  final String? priority;
  const TaskFilter({this.assigneeId, this.priority});

  bool get isActive => assigneeId != null || priority != null;
}

class TaskBoardState {
  final List<TaskModel> todo;
  final List<TaskModel> doing;
  final List<TaskModel> done;
  final TaskFilter filter;
  final bool isLoading;
  final String? error;

  const TaskBoardState({
    this.todo  = const [],
    this.doing = const [],
    this.done  = const [],
    this.filter = const TaskFilter(),
    this.isLoading = false,
    this.error,
  });

  List<TaskModel> column(String status) => switch (status) {
        'todo'  => todo,
        'doing' => doing,
        _       => done,
      };

  TaskModel? findById(String id) {
    for (final t in [...todo, ...doing, ...done]) {
      if (t.id == id) return t;
    }
    return null;
  }

  TaskBoardState copyWith({
    List<TaskModel>? todo,
    List<TaskModel>? doing,
    List<TaskModel>? done,
    TaskFilter? filter,
    bool? isLoading,
    String? error,
  }) =>
      TaskBoardState(
        todo:  todo  ?? this.todo,
        doing: doing ?? this.doing,
        done:  done  ?? this.done,
        filter: filter ?? this.filter,
        isLoading: isLoading ?? this.isLoading,
        error: error,
      );

  TaskBoardState withColumn(String status, List<TaskModel> tasks) =>
      switch (status) {
        'todo'  => copyWith(todo: tasks),
        'doing' => copyWith(doing: tasks),
        _       => copyWith(done: tasks),
      };
}

final taskBoardProvider =
    StateNotifierProvider<TaskBoardController, TaskBoardState>((ref) {
  return TaskBoardController(
    ref,
    ref.read(taskRepositoryProvider),
    ref.read(webSocketServiceProvider),
  );
});

class TaskBoardController extends StateNotifier<TaskBoardState> {
  final Ref _ref;
  final TaskRepository _repo;
  final WebSocketService _ws;
  final _session = SessionService();
  final List<StreamSubscription<dynamic>> _subs = [];
  String _currentProjectId = '';
  String? _boundProjectId;

  TaskBoardController(this._ref, this._repo, [WebSocketService? ws])
      : _ws = ws ?? WebSocketService(),
        super(const TaskBoardState());

  static String _msg(Object e) => e.toString().replaceFirst('Exception: ', '');

  // silent = tải lại nền (sự kiện real-time), không hiện spinner làm nháy bảng.
  Future<void> loadTasks(String projectId, {bool silent = false}) async {
    if (projectId.isEmpty) return;

    final switched = _currentProjectId != projectId;
    _currentProjectId = projectId;
    state = state.copyWith(isLoading: !silent || switched, error: null);

    try {
      final data = await _repo.getBoard(
        projectId,
        assigneeId: state.filter.assigneeId,
        priority: state.filter.priority,
      );
      state = state.copyWith(
        todo: data.todo,
        doing: data.doing,
        done: data.done,
        isLoading: false,
      );
      // Luôn đồng bộ thông báo trên TOÀN BỘ task của dự án, không áp bộ lọc
      // UI hiện tại — nếu dùng data đã lọc, các task bị filter ẩn đi sẽ bị
      // hiểu nhầm là "không còn liên quan" và bị hủy lịch nhầm.
      List<TaskModel> allTasks;
      if (state.filter.isActive) {
        final unfiltered = await _repo.getBoard(projectId);
        allTasks = [...unfiltered.todo, ...unfiltered.doing, ...unfiltered.done];
      } else {
        allTasks = [...data.todo, ...data.doing, ...data.done];
      }
      await _syncNotifications(projectId, allTasks);
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _msg(e));
    }

    _bindProject(projectId);
  }

  Future<void> _syncNotifications(String projectId, List<TaskModel> tasks) async {
    try {
      final userId = await _session.getUserId();
      if (userId == null) return;
      final projectName = _ref.read(kanbanTargetProvider).projectName;
      await LocalNotificationService().syncProjectNotifications(
        projectId: projectId,
        projectName: projectName,
        tasks: tasks,
        currentUserId: userId,
      );
    } catch (_) {
      // Best-effort: không để lỗi đồng bộ thông báo ảnh hưởng tới việc tải bảng Kanban.
    }
  }

  // Vào phòng dự án và lắng nghe thay đổi; chỉ đăng ký lại khi đổi dự án.
  void _bindProject(String projectId) {
    if (_boundProjectId == projectId) return;
    _unbind();
    _boundProjectId = projectId;
    _ws.joinProject(projectId);
    for (final event in const [
      'task_created', 'task_updated', 'task_moved', 'task_deleted',
    ]) {
      _subs.add(_ws.events(event).listen(
            (_) => loadTasks(projectId, silent: true),
          ));
    }
  }

  void _unbind() {
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    final old = _boundProjectId;
    if (old != null) _ws.leaveProject(old);
    _boundProjectId = null;
  }

  void leaveRoom() => _unbind();

  @override
  void dispose() {
    _unbind();
    super.dispose();
  }

  Future<void> setFilter(TaskFilter filter) async {
    state = state.copyWith(filter: filter);
    await loadTasks(_currentProjectId, silent: true);
  }

  // Trả về null nếu thành công, hoặc lỗi THẬT nếu thất bại
  Future<String?> createTask({
    required String title,
    String? description,
    String? assigneeId,
    String? dueDate,
    String priority = 'medium',
  }) async {
    if (_currentProjectId.isEmpty) {
      return 'Chưa xác định được dự án — vui lòng mở lại bảng Kanban';
    }
    try {
      await _repo.createTask(
        projectId:   _currentProjectId,
        title:       title,
        description: description,
        assigneeId:  assigneeId,
        dueDate:     dueDate,
        priority:    priority,
      );
      await loadTasks(_currentProjectId, silent: true);
      return null;
    } catch (e) {
      return _msg(e);
    }
  }

  // Kéo thả: cập nhật giao diện ngay, lỗi thì hoàn tác.
  // targetIndex là vị trí trong cột đích TÍNH SAU KHI bỏ task đang kéo ra.
  Future<String?> moveTask(
    String taskId,
    String newStatus,
    int targetIndex,
  ) async {
    final before = state;
    final task = before.findById(taskId);
    if (task == null) return 'Không tìm thấy công việc';

    final source = before.column(task.status).where((t) => t.id != taskId).toList();
    final dest = task.status == newStatus
        ? source
        : before.column(newStatus).toList();
    final index = targetIndex.clamp(0, dest.length);
    dest.insert(index, task.copyWith(status: newStatus));

    var next = before.withColumn(task.status, source);
    next = next.withColumn(newStatus, dest);
    state = next;

    try {
      await _repo.moveTask(taskId, newStatus, targetIndex: targetIndex);
      await loadTasks(_currentProjectId, silent: true);
      return null;
    } catch (e) {
      state = before;
      return _msg(e);
    }
  }

  Future<String?> updateTask(
    String taskId, {
    String? title,
    String? description,
    String? priority,
    String? assigneeId,
    String? dueDate,
    bool dueHasTime = false,
    bool clearAssignee = false,
    bool clearDueDate = false,
  }) async {
    try {
      await _repo.updateTask(
        taskId,
        title: title,
        description: description,
        priority: priority,
        assigneeId: assigneeId,
        dueDate: dueDate,
        dueHasTime: dueHasTime,
        clearAssignee: clearAssignee,
        clearDueDate: clearDueDate,
      );
      await loadTasks(_currentProjectId, silent: true);
      return null;
    } catch (e) {
      return _msg(e);
    }
  }

  Future<String?> updateAssignee(String taskId, String assigneeId) =>
      updateTask(taskId, assigneeId: assigneeId);

  Future<String?> deleteTask(String taskId) async {
    try {
      await _repo.deleteTask(taskId);
      await loadTasks(_currentProjectId, silent: true);
      return null;
    } catch (e) {
      return _msg(e);
    }
  }
}

// ── Bình luận task ──

class TaskCommentsState {
  final List<TaskCommentModel> comments;
  final bool isLoading;
  final String? error;

  const TaskCommentsState({
    this.comments = const [],
    this.isLoading = false,
    this.error,
  });

  TaskCommentsState copyWith({
    List<TaskCommentModel>? comments,
    bool? isLoading,
    String? error,
  }) =>
      TaskCommentsState(
        comments: comments ?? this.comments,
        isLoading: isLoading ?? this.isLoading,
        error: error,
      );
}

final taskCommentsProvider = StateNotifierProvider.autoDispose
    .family<TaskCommentsController, TaskCommentsState, String>((ref, taskId) {
  return TaskCommentsController(
    taskId,
    ref.read(taskRepositoryProvider),
    ref.read(webSocketServiceProvider),
  );
});

class TaskCommentsController extends StateNotifier<TaskCommentsState> {
  final String _taskId;
  final TaskRepository _repo;
  final WebSocketService _ws;
  final List<StreamSubscription<dynamic>> _subs = [];

  TaskCommentsController(this._taskId, this._repo, this._ws)
      : super(const TaskCommentsState()) {
    _subs.add(_ws.events('task_comment_added').listen((data) {
      if (data is! Map || data['taskId']?.toString() != _taskId) return;
      final raw = data['comment'];
      if (raw is! Map) return;
      final comment =
          TaskCommentModel.fromJson(Map<String, dynamic>.from(raw));
      _append(comment);
    }));
    _subs.add(_ws.events('task_comment_deleted').listen((data) {
      if (data is! Map || data['taskId']?.toString() != _taskId) return;
      final commentId = data['commentId']?.toString();
      state = state.copyWith(
        comments: state.comments.where((c) => c.id != commentId).toList(),
      );
    }));
  }

  static String _msg(Object e) => e.toString().replaceFirst('Exception: ', '');

  // Hiện bình luận ngay sau khi gửi hoặc nhận qua socket; khử trùng để
  // echo real-time của chính bình luận vừa gửi không bị thêm 2 lần.
  void _append(TaskCommentModel comment) {
    if (state.comments.any((c) => c.id == comment.id)) return;
    state = state.copyWith(comments: [...state.comments, comment]);
  }

  Future<void> load() async {
    state = state.copyWith(isLoading: true, error: null);
    try {
      final comments = await _repo.getComments(_taskId);
      state = state.copyWith(comments: comments, isLoading: false);
    } catch (e) {
      state = state.copyWith(isLoading: false, error: _msg(e));
    }
  }

  Future<String?> add(String content) async {
    try {
      _append(await _repo.addComment(_taskId, content));
      return null;
    } catch (e) {
      return _msg(e);
    }
  }

  Future<String?> remove(String commentId) async {
    try {
      await _repo.deleteComment(_taskId, commentId);
      return null;
    } catch (e) {
      return _msg(e);
    }
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    super.dispose();
  }
}
