import 'dart:async';

import 'package:e4pix/services/app/preferences_file.dart';
import 'package:e4pix/services/app/third_party_licenses.dart';
import 'package:e4pix/services/app/upgrade_backup.dart';
import 'package:e4pix/services/debug/debug_log_service.dart';
import 'package:e4pix/services/hdr/raw_merge_job.dart';
import 'package:e4pix/services/notifications/notification_manager.dart';
import 'package:e4pix/widgets/app/app_exit_guard.dart';
import 'package:e4pix/widgets/app/stylus_mode_guard.dart';
import 'package:flutter/material.dart';
import './core/theme/app_theme.dart';
import 'screens/develop_screen.dart';
import '../../state/providers.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dynamic_color/dynamic_color.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  debugPrint = (String? message, {int? wrapWidth}) {
    DebugLogService.instance.add(message ?? '');
  };
  // 没人接的异步错误引擎只打到控制台，这里也记进日志
  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    debugPrint('[Uncaught] $error\n$stack');
    return false;
  };

  registerThirdPartyLicenses();
  // 界面语言也存在设置里：先于它
  await PreferencesFile.repair();
  await EasyLocalization.ensureInitialized();
  await DebugLogService.instance.ensureLoaded();
  await NotificationManager.instance.init();

  await UpgradeBackup.run();
  final container = ProviderContainer();
  await loadSettings(container);

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: ExcludeSemantics(
        child: EasyLocalization(
          supportedLocales: const [Locale('en', 'US'), Locale('zh', 'CN')],
          path: 'assets/translations',
          fallbackLocale: const Locale('en', 'US'),
          child: const E4pixApp(),
        ),
      ),
    ),
  );
  // 上次合成时应用被杀掉留下的文件：画面出来了再收拾
  unawaited(WidgetsBinding.instance.waitUntilFirstFrameRasterized.then((_) => RawMergeJob.clearLeftovers()));
}

class E4pixApp extends ConsumerWidget {
  const E4pixApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // shader 预热
    ref.watch(shaderWarmupProvider);

    final dynamicEnabled = ref.watch(dynamicColorEnabledProvider);
    final seed = ref.watch(seedColorProvider);

    return DynamicColorBuilder(
      builder: (ColorScheme? lightDynamic, ColorScheme? darkDynamic) {
        final ColorScheme scheme = (dynamicEnabled && darkDynamic != null)
            ? darkDynamic.copyWith(brightness: Brightness.dark)
            : customColorScheme(seed);

        return MaterialApp(
          title: 'e4pix',
          debugShowCheckedModeBanner: false,
          theme: appTheme(scheme),
          localizationsDelegates: context.localizationDelegates,
          supportedLocales: context.supportedLocales,
          locale: context.locale,
          home: const StylusModeGuard(child: AppExitGuard(child: DevelopScreen())),
        );
      },
    );
  }
}
