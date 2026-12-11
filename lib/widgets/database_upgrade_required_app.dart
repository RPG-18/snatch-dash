import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_localizations.dart';
import '../theme/app_theme.dart';

class DatabaseUpgradeRequiredApp extends StatelessWidget {
  const DatabaseUpgradeRequiredApp({
    required this.databaseVersion,
    required this.supportedVersion,
    super.key,
  });

  final int databaseVersion;
  final int supportedVersion;
  static final _releases = Uri.https(
    'github.com',
    '/RPG-18/snatch-dash/releases',
  );

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'SnatchDash',
    debugShowCheckedModeBanner: false,
    theme: buildOpenDashTheme(),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Builder(
      builder: (context) {
        final l10n = AppLocalizations.of(context)!;
        return Scaffold(
          body: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.update, size: 48),
                      const SizedBox(height: 20),
                      Text(
                        l10n.databaseTooNewTitle,
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        l10n.databaseTooNewBody(
                          databaseVersion,
                          supportedVersion,
                        ),
                      ),
                      const SizedBox(height: 24),
                      FilledButton(
                        onPressed: () async {
                          var opened = false;
                          try {
                            opened = await launchUrl(
                              _releases,
                              mode: LaunchMode.externalApplication,
                            );
                          } catch (_) {
                            // The blocked database stays untouched even if no browser can open.
                          }
                          if (!opened && context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(l10n.databaseOpenReleasesFailed),
                              ),
                            );
                          }
                        },
                        child: Text(l10n.databaseOpenReleases),
                      ),
                      const SizedBox(height: 12),
                      SelectableText(_releases.toString()),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}
