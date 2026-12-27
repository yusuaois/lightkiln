import 'dart:async';

import 'package:lightkiln/services/app/e4pix_data.dart';
import 'package:lightkiln/services/app/preferences_file.dart';
import 'package:lightkiln/services/app/third_party_licenses.dart';
import 'package:lightkiln/services/app/upgrade_backup.dart';
import 'package:lightkiln/services/debug/debug_log_service.dart';
import 'package:lightkiln/services/debug/error_log.dart';
import 'package:lightkiln/services/debug/run_log.dart';
import 'package:lightkiln/services/hdr/raw_merge_job.dart';
import 'package:lightkiln/services/notifications/notification_manager.dart';
import 'package:lightkiln/widgets/app/app_exit_guard.dart';
import 'package:lightkiln/widgets/app/stylus_mode_guard.dart';
import 'package:lightkiln/widgets/app/window_frame.dart';
import 'package:lightkiln/widgets/tour/tour.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import './core/theme/app_theme.dart';
import 'screens/develop_screen.dart';
import '../../state/providers.dart';
import 'state/open_photo_line.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dynamic_color/dynamic_color.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  debugPrint = (String? message, {int? wrapWidth}) {
    DebugLogService.instance.add(message ?? '');
  };
  RunLog.start();
  logUncaughtErrors();

  // No light scrim over the app behind the navigation bar of Android.
  SystemChrome.setSystemUIOverlayStyle(
    SystemUiOverlayStyle.light.copyWith(systemNavigationBarContrastEnforced: false),
  );

  registerThirdPartyLicenses();
  // Both before the localization, which reads the language from the settings.
  await E4pixData.copy();
  await PreferencesFile.repair();
  await EasyLocalization.ensureInitialized();
  await DebugLogService.instance.ensureLoaded();
  RunLog.loaded();
  await NotificationManager.instance.init();

  await UpgradeBackup.run();
  final container = ProviderContainer();
  RunLog.openPhoto = () => describeOpenPhoto(container);
  // The first frame also needs to know who draws the title bar.
  await Future.wait([loadSettings(container), container.read(windowFrameProvider.notifier).loaded]);

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: ExcludeSemantics(
        child: EasyLocalization(
          supportedLocales: const [Locale('en', 'US'), Locale('zh', 'CN')],
          path: 'assets/translations',
          fallbackLocale: const Locale('en', 'US'),
          child: const LightkilnApp(),
        ),
      ),
    ),
  );
  unawaited(
    WidgetsBinding.instance.waitUntilFirstFrameRasterized.then((_) {
      if (defaultTargetPlatform == TargetPlatform.windows) container.read(iconStyleProvider.notifier).restore();
      // Files left behind when the app was killed during a merge.
      return RawMergeJob.clearLeftovers();
    }),
  );
}

class LightkilnApp extends ConsumerWidget {
  const LightkilnApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Warm up the shaders.
    ref.watch(shaderWarmupProvider);

    final dynamicEnabled = ref.watch(dynamicColorEnabledProvider);
    final seed = ref.watch(seedColorProvider);

    return DynamicColorBuilder(
      builder: (ColorScheme? lightDynamic, ColorScheme? darkDynamic) {
        final ColorScheme scheme = (dynamicEnabled && darkDynamic != null)
            ? darkDynamic.copyWith(brightness: Brightness.dark)
            : customColorScheme(seed);

        return MaterialApp(
          title: 'Lightkiln',
          debugShowCheckedModeBanner: false,
          theme: appTheme(scheme),
          localizationsDelegates: context.localizationDelegates,
          supportedLocales: context.supportedLocales,
          locale: context.locale,
          navigatorObservers: [WindowFrame.observer],
          builder: (_, child) => WindowFrame(child: child!),
          home: const StylusModeGuard(child: AppExitGuard(child: TourStarter(child: DevelopScreen()))),
        );
      },
    );
  }
}
