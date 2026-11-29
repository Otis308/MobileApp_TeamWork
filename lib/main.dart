import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'core/services/local_notification_service.dart';
import 'teamwork.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await LocalNotificationService().init();
  runApp(
    const ProviderScope(
      child: TeamWork(),
    ),
  );
}
