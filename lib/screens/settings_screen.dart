import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:opendash_dash_engine/opendash_dash_engine.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_localizations.dart';
import '../models/offline_map.dart';
import '../state/app_update_controller.dart';
import '../state/auto_update_settings.dart';
import '../state/currency_settings.dart';
import '../state/dash_engine_state.dart';
import '../state/map_theme_settings.dart';
import '../state/map_tile_cache.dart';
import '../state/offline_maps_controller.dart';
import '../state/update_channel_settings.dart';
import '../util/app_logger.dart';
import '../util/byte_size.dart';
import '../util/github_release.dart';
import '../widgets/text_prompt_dialog.dart';
import 'voice_settings_screen.dart';

/// "More" tab: connection, offline maps, map theme, currency and voice settings.
///
/// Ports `SettingsScreen.kt`'s connection section (`DashConfig` via the native
/// engine's `getConfig`/`setSsid`/`setWifiPassword`/`forgetDash`).
/// Firebase auth was dropped from this port. Media/call notification access
/// deep-links to system settings, since Android grants it outside the app.
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen>
    with WidgetsBindingObserver {
  DashConfigView? _config;
  bool _notificationAccessGranted = false;
  bool _sharingLogs = false;

  /// Battery-optimisation status, or null until the first answer arrives.
  ///
  /// Here rather than inside `_BackgroundWorkCard` because this class is
  /// already a [WidgetsBindingObserver] re-reading a permission on resume for
  /// [_notificationAccessGranted] — the identical hook for the identical
  /// reason. A second observer on one screen is two copies of the same
  /// lifecycle logic to keep in step.
  BatteryOptimisationStatus? _backgroundStatus;

  /// Same race as [_configGeneration], and it bites in the same place: a
  /// resume right after `initState` puts two reads in flight, and the older
  /// answer landing last reverts the card to "restricted" just after the
  /// exemption was granted — which is what the resume hook exists to prevent.
  int _backgroundGeneration = 0;

  // `_loadConfig` is called from `initState` and from three separate onTap
  // handlers below (forget/ssid/password) — without this guard, whichever
  // call happens to resolve last wins, which can flash a stale config back
  // over a fresher one if two of them race.
  int _configGeneration = 0;

  /// One re-drive of the install flow per visit to the system permission screen.
  /// Reset whenever the controller leaves [AppUpdateStatus.needsInstallPermission],
  /// so a later, genuine permission prompt still gets its retry.
  bool _installPermissionRedriven = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadConfig();
    _loadNotificationAccess();
    _loadBackgroundStatus();
    // Deferred a tick: refresh() writes Riverpod state synchronously before
    // its first await, and doing that straight from initState() (still part
    // of this frame's widget-tree build) trips Riverpod's "modified a
    // provider while the widget tree was building" guard.
    Future.microtask(() => ref.read(mapTileCacheProvider.notifier).refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Leaving the app arms the next re-drive. Resetting on resume instead (as
    // this first did) spent the single attempt on the trip *to* the permission
    // screen — the status is still needsInstallPermission on the way out and on
    // the way back — so the visit where the rider actually granted it did
    // nothing, and the update sat stuck until an app restart.
    if (state == AppLifecycleState.paused) _installPermissionRedriven = false;
    // The user grants notification access in system settings, outside the
    // app; re-check when they come back so the status stays current.
    if (state == AppLifecycleState.resumed) {
      _loadNotificationAccess();
      // The battery prompt is another activity too — see [_backgroundStatus].
      _loadBackgroundStatus();
      // Same story for "install unknown apps": granted in system settings,
      // outside the app. There's no install-time callback, so re-drive the flow
      // on return — but only once, and only for a resume that plausibly *is* the
      // return from that dialog. Re-driving on every resume restarted the whole
      // download-and-install on any trip out of the app — the permission screen,
      // a notification, a phone call — while the state still read
      // needsInstallPermission.
      final status = ref.read(appUpdateControllerProvider).status;
      if (status == AppUpdateStatus.needsInstallPermission &&
          !_installPermissionRedriven) {
        _installPermissionRedriven = true;
        ref.read(appUpdateControllerProvider.notifier).downloadAndInstall();
      }
    }
  }

  Future<void> _loadConfig() async {
    final generation = ++_configGeneration;
    final config = await DashEngine.instance.getConfig();
    if (!mounted) return;
    if (generation != _configGeneration) return; // superseded by a newer load
    setState(() => _config = config);
  }

  Future<void> _loadNotificationAccess() async {
    final granted = await DashEngine.instance.isNotificationAccessGranted();
    if (mounted) setState(() => _notificationAccessGranted = granted);
  }

  Future<void> _loadBackgroundStatus() async {
    final generation = ++_backgroundGeneration;
    final BatteryOptimisationStatus status;
    try {
      status = await DashEngine.instance.batteryOptimisationStatus();
    } catch (_) {
      // The plugin answers NO_ENGINE while the controller is being rebuilt.
      // Retrying once matters because the alternative is not "a stale card" —
      // with no answer at all the card never renders, so a rider who opens
      // Settings and never backgrounds the app never sees it, and on a Huawei
      // never sees the EMUI steps either.
      if (_backgroundStatus == null && mounted) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (mounted && generation == _backgroundGeneration) {
          unawaited(_loadBackgroundStatus());
        }
      }
      return;
    }
    if (!mounted) return;
    if (generation != _backgroundGeneration) return; // superseded
    setState(() => _backgroundStatus = status);
  }

  @override
  Widget build(BuildContext context) {
    final engine = ref.watch(dashEngineStateProvider);
    final currency = ref.watch(currencySettingsProvider);
    final installedPacks =
        ref.watch(installedPacksProvider) ?? const <InstalledPack>[];
    final mapTheme = ref.watch(mapThemeSettingsProvider);
    final l10n = AppLocalizations.of(context)!;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            l10n.settingsDashConnection,
            style: Theme.of(context).textTheme.labelLarge,
          ),
          const SizedBox(height: 8),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.wifi),
                  title: Text(
                    _config?.ssid.isNotEmpty == true
                        ? _config!.ssid
                        : l10n.settingsNotPaired(_config?.ssidPrefix ?? 'RE_'),
                  ),
                  subtitle: Text(
                    // Upper-cased to match the native enums as the ride file
                    // and logcat print them: this subtitle exists to be read
                    // next to those, and Pigeon's Dart enums are lower case.
                    l10n.settingsStageWifi(
                      engine.stage.name.toUpperCase(),
                      engine.wifiStatus.name.toUpperCase(),
                    ),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.edit_outlined),
                  title: Text(l10n.settingsSetExactSsid),
                  onTap: () => _showSsidDialog(context, l10n),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.password_outlined),
                  title: Text(l10n.settingsSetWifiPassword),
                  subtitle: Text(l10n.settingsDefaultPasswordSub),
                  onTap: () => _showPasswordDialog(context, l10n),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.link_off),
                  title: Text(l10n.settingsForgetDash),
                  subtitle: Text(l10n.settingsForgetDashSub),
                  onTap: () async {
                    await DashEngine.instance.forgetDash();
                    await _loadConfig();
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          // Here, under the dash card, because that is what it is about: the
          // system stopping this app is indistinguishable from the dash going
          // quiet, and a rider looking for "why did the map freeze" looks here.
          //
          // It owns the gap BELOW itself and has no spacer around it: the card
          // renders nothing until the first status arrives, and a spacer on
          // each side would leave 32px of blank that reflows on first paint —
          // permanently, if the status never comes.
          _BackgroundWorkCard(
            status: _backgroundStatus,
            onChanged: _loadBackgroundStatus,
          ),
          Card(
            child: ListTile(
              leading: const Icon(Icons.download_for_offline_outlined),
              title: Text(l10n.settingsOfflineMapsTitle),
              subtitle: Text(
                l10n.settingsOfflineMapsSubtitle(
                  installedPacks.length,
                  formatByteSize(
                    l10n,
                    installedPacks.fold<int>(0, (sum, p) => sum + p.sizeBytes),
                  ),
                ),
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => context.push('/more/offline-maps'),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            l10n.settingsMapTheme,
            style: Theme.of(context).textTheme.labelLarge,
          ),
          const SizedBox(height: 8),
          Card(
            child: RadioGroup<MapTheme>(
              groupValue: mapTheme,
              onChanged: (v) {
                if (v != null) {
                  ref.read(mapThemeSettingsProvider.notifier).select(v);
                }
              },
              child: Column(
                children: [
                  RadioListTile<MapTheme>(
                    value: MapTheme.light,
                    title: Text(l10n.settingsMapThemeLight),
                  ),
                  RadioListTile<MapTheme>(
                    value: MapTheme.dark,
                    title: Text(l10n.settingsMapThemeDark),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            l10n.settingsCurrency,
            style: Theme.of(context).textTheme.labelLarge,
          ),
          const SizedBox(height: 8),
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<OpenDashCurrency>(
                  value: currency,
                  isExpanded: true,
                  items: [
                    for (final c in OpenDashCurrency.values)
                      DropdownMenuItem(
                        value: c,
                        child: Text(
                          '${currencyDisplayName(l10n, c)} (${c.symbol})',
                        ),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) {
                      ref.read(currencySettingsProvider.notifier).select(v);
                    }
                  },
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: const Icon(Icons.record_voice_over_outlined),
              title: Text(l10n.settingsVoiceTitle),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => showVoiceSettingsSheet(context),
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: Icon(
                _notificationAccessGranted
                    ? Icons.notifications_active_outlined
                    : Icons.notifications_off_outlined,
              ),
              title: Text(l10n.settingsMediaAccessTitle),
              subtitle: Text(
                _notificationAccessGranted
                    ? l10n.settingsMediaAccessGranted
                    : l10n.settingsMediaAccessNotGranted,
              ),
              trailing: _notificationAccessGranted
                  ? const Icon(Icons.check_circle_outline)
                  : null,
              onTap: _notificationAccessGranted
                  ? null
                  : () => DashEngine.instance.openNotificationAccessSettings(),
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: const Icon(Icons.bug_report_outlined),
              title: Text(l10n.settingsLogsTitle),
              subtitle: Text(l10n.settingsLogsSubtitle),
              onTap: () => context.push('/more/logs'),
              trailing: IconButton(
                icon: _sharingLogs
                    ? const SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.ios_share),
                tooltip: l10n.settingsLogsShareFile,
                onPressed: _sharingLogs ? null : () => _shareLogFile(l10n),
              ),
            ),
          ),
          const SizedBox(height: 16),
          const _MapCacheCard(),
          const SizedBox(height: 16),
          Text(
            l10n.settingsUpdatesTitle,
            style: Theme.of(context).textTheme.labelLarge,
          ),
          const SizedBox(height: 8),
          const _UpdatesCard(),
          const SizedBox(height: 16),
          Card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.info_outline),
                      const SizedBox(height: 8),
                      Text(
                        l10n.settingsAboutTitle,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      Text(
                        l10n.settingsAboutSubtitle,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ],
                  ),
                ),
                _AboutLink(
                  label: l10n.settingsAboutYandexTermsLink,
                  url: 'https://yandex.ru/legal/maps_api',
                ),
                // The dash frame carries no attribution of its own: MapLibre's
                // logo and attribution line are switched off in
                // MapSnapshotProvider because at 526×300 under a round bezel
                // they cost a visible share of the frame (review-spec.md, C6).
                // That makes this card the only place the offline corpus is
                // credited, so these rows are a licence requirement, not a
                // courtesy — see plan.md 4.6.
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      l10n.settingsAboutMapDataTitle,
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                  ),
                ),
                _AboutLink(
                  label: l10n.settingsAboutOsmLink,
                  url: 'https://www.openstreetmap.org/copyright',
                ),
                _AboutLink(
                  label: l10n.settingsAboutOpenMapTilesLink,
                  url: 'https://openmaptiles.org/',
                ),
                _AboutLink(
                  label: l10n.settingsAboutMapLibreLink,
                  url: 'https://maplibre.org/',
                ),
                _AboutLink(
                  label: l10n.settingsAboutFontsLink,
                  url: 'https://github.com/openmaptiles/fonts',
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _shareLogFile(AppLocalizations l10n) async {
    if (_sharingLogs) return;
    setState(() => _sharingLogs = true);
    try {
      final files = await persistedLogFiles();
      final zipPath = await DashEngine.instance.exportDiagnostics(
        files.map((f) => f.path).toList(),
      );
      if (!mounted) return;
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(zipPath, mimeType: 'application/zip')],
          subject: l10n.settingsLogsShareSubject,
        ),
      );
    } catch (error, stack) {
      talker.error('Diagnostics sharing failed', error, stack);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.settingsLogsShareFailed)),
        );
      }
    } finally {
      if (mounted) setState(() => _sharingLogs = false);
    }
  }

  void _showSsidDialog(BuildContext context, AppLocalizations l10n) {
    unawaited(
      showDialog<bool>(
        context: context,
        builder: (dialogContext) => TextPromptDialog(
          title: l10n.settingsSsidDialogTitle,
          label: l10n.settingsExactSsidLabel,
          initial: _config?.ssid ?? '',
          // 32 is the 802.11 cap on an SSID, so nothing longer can name a real
          // network anyway. Enforced here because the native side puts the SSID
          // through an RSA-1024 block in DashAuth.buildKeyPacket, which overflows
          // (and fails the session) somewhere past 85 bytes.
          maxLength: 32,
          onSave: (value) => DashEngine.instance.setSsid(value.trim()),
          saveFailed: l10n.settingsSaveFailed,
        ),
      ).then((saved) async {
        if (saved ?? false) await _loadConfig();
      }),
    );
  }

  void _showPasswordDialog(BuildContext context, AppLocalizations l10n) {
    unawaited(
      showDialog<bool>(
        context: context,
        builder: (dialogContext) => TextPromptDialog(
          title: l10n.settingsWifiPasswordDialogTitle,
          label: l10n.settingsPasswordLabel,
          initial: _config?.password ?? '',
          onSave: DashEngine.instance.setWifiPassword,
          saveFailed: l10n.settingsSaveFailed,
        ),
      ).then((saved) async {
        if (saved ?? false) await _loadConfig();
      }),
    );
  }
}

// Links share the About card icon's left edge.
class _AboutLink extends StatelessWidget {
  const _AboutLink({required this.label, required this.url});

  final String label;
  final String url;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      dense: true,
      title: Text(
        label,
        style: TextStyle(
          color: Theme.of(context).colorScheme.primary,
          decoration: TextDecoration.underline,
        ),
      ),
      onTap: () =>
          launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
    );
  }
}

/// Whether the system will let the app keep feeding the dash with the screen
/// off, and the button that asks it to.
///
/// Stateless over [status] — the screen owns the reading and the resume hook,
/// because it already had both for notification access (see
/// `_SettingsScreenState._backgroundStatus`).
///
/// Renders nothing until the first answer: a card that flashes "restricted"
/// and then corrects itself teaches the rider not to read it.
class _BackgroundWorkCard extends StatefulWidget {
  const _BackgroundWorkCard({required this.status, required this.onChanged});

  final BatteryOptimisationStatus? status;

  /// Re-read the status. Called when the prompt could not be shown, and when
  /// the platform says there was nothing to ask for.
  final Future<void> Function() onChanged;

  @override
  State<_BackgroundWorkCard> createState() => _BackgroundWorkCardState();
}

class _BackgroundWorkCardState extends State<_BackgroundWorkCard> {
  /// Disables the button while the prompt is being opened.
  ///
  /// The system prompt is a translucent dialog activity, so the app only goes
  /// `inactive` and the button stays hittable for the frames before it is
  /// covered — a double tap on a button that looks inert for ~200 ms opens two
  /// dialogs, and the rider dismisses one exemption prompt to find another
  /// behind it.
  bool _asking = false;

  Future<void> _ask() async {
    setState(() => _asking = true);
    try {
      final shown = await DashEngine.instance
          .requestIgnoreBatteryOptimisations();
      // `false` is the platform saying "already exempt, nothing to ask" — it
      // avoids an error code precisely so the UI can refresh instead of
      // reporting a failure. Without this the button would do nothing at all
      // when the exemption was granted between the last read and the tap.
      if (!shown) await widget.onChanged();
    } catch (_) {
      // When the prompt DOES open, the app is backgrounded and the screen's
      // resume hook brings the state back. When it does not — no activity,
      // nothing handling the intent — there is no resume, so a silent catch
      // made the button do literally nothing.
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l10n.settingsBackgroundUnavailable)),
      );
      await widget.onChanged();
    } finally {
      if (mounted) setState(() => _asking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final status = widget.status;
    if (status == null) return const SizedBox.shrink();

    final ignoring = status.ignoring;
    final canAsk = status.canAsk;
    final emui = status.emuiWorkaroundNeeded;

    return Padding(
      // Only when visible — see the call site for why the spacing lives here.
      padding: const EdgeInsets.only(bottom: 16),
      child: Card(
        child: Column(
          children: [
            ListTile(
              leading: Icon(
                ignoring
                    ? Icons.check_circle_outline
                    : Icons.battery_alert_outlined,
                color: ignoring ? null : theme.colorScheme.error,
              ),
              title: Text(l10n.settingsBackgroundTitle),
              subtitle: Text(
                ignoring
                    ? l10n.settingsBackgroundAllowed
                    : l10n.settingsBackgroundRestricted,
              ),
            ),
            if (!ignoring)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    canAsk
                        ? l10n.settingsBackgroundWhy
                        : l10n.settingsBackgroundUnavailable,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ),
            if (!ignoring && canAsk)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(
                    onPressed: _asking ? null : _ask,
                    child: Text(l10n.settingsBackgroundButton),
                  ),
                ),
              ),
            // Shown even when the exemption IS granted: on these phones
            // PowerGenie kills background apps independently of Doze, so the
            // exemption is only half of what keeps a ride alive.
            if (emui)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.settingsBackgroundEmuiTitle,
                      style: theme.textTheme.labelLarge,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      l10n.settingsBackgroundEmuiBody,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Size + manual clear for Yandex MapKit's own on-disk tile cache
/// (`mapkit.storageManager`, wrapped by `mapTileCacheProvider`) — see
/// spec/settings_screen.md's "Кеш карты" card. The screen kicks off the
/// first `refresh()` from `initState`; this widget only renders whatever
/// state that (and `clear()`) produce.
class _MapCacheCard extends ConsumerWidget {
  const _MapCacheCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final cache = ref.watch(mapTileCacheProvider);
    final notifier = ref.read(mapTileCacheProvider.notifier);
    final busy =
        cache.status == MapTileCacheStatus.computing ||
        cache.status == MapTileCacheStatus.clearing;
    final canClear =
        cache.status == MapTileCacheStatus.idle && (cache.sizeBytes ?? 0) > 0;

    return Card(
      child: ListTile(
        leading: const Icon(Icons.layers_clear_outlined),
        title: Text(l10n.settingsMapCacheTitle),
        subtitle: cache.status == MapTileCacheStatus.error
            ? Text(l10n.settingsMapCacheUnknown)
            : cache.sizeBytes != null
            ? Text(
                l10n.settingsMapCacheSize(
                  formatByteSize(l10n, cache.sizeBytes!),
                ),
              )
            : null,
        trailing: busy
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : TextButton(
                onPressed: canClear ? notifier.clear : null,
                child: Text(l10n.settingsMapCacheClearButton),
              ),
      ),
    );
  }
}

/// Self-update card: current version, stable/nightly channel toggle, and the
/// check → download → install flow driven by `AppUpdateController`. See
/// `github_release.dart` (what "newer" means per channel) and
/// `apk_installer.dart`/`MainActivity.kt` (how the downloaded APK actually
/// gets installed) for the rest of the pieces.
class _UpdatesCard extends ConsumerWidget {
  const _UpdatesCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final packageInfo = ref.watch(packageInfoProvider);
    final autoUpdate = ref.watch(autoUpdateSettingsProvider);
    final channel = ref.watch(updateChannelSettingsProvider);
    final update = ref.watch(appUpdateControllerProvider);
    final notifier = ref.read(appUpdateControllerProvider.notifier);

    return Card(
      child: Column(
        children: [
          ListTile(
            leading: const Icon(Icons.system_update_outlined),
            title: packageInfo.when(
              data: (info) =>
                  Text(l10n.settingsUpdatesCurrentVersion(info.version)),
              loading: () => null,
              error: (_, _) => null,
            ),
          ),
          ListTile(
            // Empty leading matches the Icon above's footprint (same trick as
            // the About card below), so the button's left edge lines up with
            // "Текущая версия" instead of starting flush with the card edge.
            leading: const SizedBox(width: 24, height: 24),
            title: Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                // Strip the button's own padding/min-size so its label text
                // starts exactly where the title text above it does, rather
                // than a button-sized indent further in.
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: update.status == AppUpdateStatus.checking
                    ? null
                    : notifier.checkForUpdate,
                child: Text(l10n.settingsUpdatesCheckButton),
              ),
            ),
            trailing: update.status == AppUpdateStatus.checking
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : null,
          ),
          const Divider(height: 1),
          SwitchListTile(
            secondary: const Icon(Icons.autorenew),
            title: Text(l10n.settingsUpdatesAutoUpdate),
            value: autoUpdate,
            onChanged: (enabled) => ref
                .read(autoUpdateSettingsProvider.notifier)
                .setEnabled(enabled),
          ),
          // Only the channel switch depends on auto-update; manual check
          // results and installation actions stay visible independently.
          AnimatedSize(
            duration: const Duration(milliseconds: 200),
            child: !autoUpdate
                ? const SizedBox(width: double.infinity)
                : Column(
                    children: [
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.science_outlined),
                        title: Text(l10n.settingsUpdatesChannelNightly),
                        subtitle: Text(l10n.settingsUpdatesChannelNightlySub),
                        value: channel == UpdateChannel.nightly,
                        onChanged: (nightly) {
                          ref
                              .read(updateChannelSettingsProvider.notifier)
                              .select(
                                nightly
                                    ? UpdateChannel.nightly
                                    : UpdateChannel.stable,
                              );
                          // Old status/release referred to the previous channel — drop it
                          // rather than show it against the new one.
                          ref.invalidate(appUpdateControllerProvider);
                        },
                      ),
                    ],
                  ),
          ),
          if (update.status != AppUpdateStatus.idle &&
              update.status != AppUpdateStatus.checking) ...[
            const Divider(height: 1),
            _UpdateStatusTile(
              update: update,
              onDownload: notifier.downloadAndInstall,
              onGrantPermission: notifier.openInstallPermissionSettings,
            ),
          ],
        ],
      ),
    );
  }
}

class _UpdateStatusTile extends StatelessWidget {
  const _UpdateStatusTile({
    required this.update,
    required this.onDownload,
    required this.onGrantPermission,
  });

  final AppUpdateState update;
  final VoidCallback onDownload;
  final VoidCallback onGrantPermission;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return switch (update.status) {
      AppUpdateStatus.upToDate => ListTile(
        leading: const Icon(Icons.check_circle_outline),
        title: Text(l10n.settingsUpdatesStatusUpToDate),
      ),
      AppUpdateStatus.available => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            leading: const Icon(Icons.new_releases_outlined),
            title: Text(
              l10n.settingsUpdatesStatusAvailable(update.release!.name),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: FilledButton(
              onPressed: onDownload,
              child: Text(l10n.settingsUpdatesDownloadButton),
            ),
          ),
        ],
      ),
      AppUpdateStatus.downloading => ListTile(
        leading: const SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        title: LinearProgressIndicator(value: update.downloadProgress),
        subtitle: Text(
          update.downloadProgress != null
              ? l10n.settingsUpdatesDownloading(
                  (update.downloadProgress! * 100).toStringAsFixed(0),
                )
              : l10n.settingsUpdatesDownloadingIndeterminate,
        ),
      ),
      AppUpdateStatus.needsInstallPermission => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            leading: const Icon(Icons.lock_outline),
            title: Text(l10n.settingsUpdatesNeedsPermission),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: FilledButton(
              onPressed: onGrantPermission,
              child: Text(l10n.settingsUpdatesGrantPermissionButton),
            ),
          ),
        ],
      ),
      AppUpdateStatus.error => ListTile(
        leading: Icon(
          Icons.error_outline,
          color: Theme.of(context).colorScheme.error,
        ),
        title: Text(l10n.settingsUpdatesStatusError(update.errorMessage ?? '')),
      ),
      AppUpdateStatus.idle ||
      AppUpdateStatus.checking => const SizedBox.shrink(),
    };
  }
}
