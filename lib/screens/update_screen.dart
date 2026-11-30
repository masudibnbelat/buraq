import 'package:flutter/material.dart';

import '../services/app_updater.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';

/// In-app update page: current version vs the latest GitHub release,
/// release notes, Download with a progress bar, then Install.
/// Reached from Settings → "Check for updates", and from the
/// "Update available" dialog Home shows once per launch.
///
/// States (kept honest, never a lie):
/// * an update exists → version rows + Download / Install.
/// * up to date → calm "You are up to date."
/// * NO release published on GitHub yet (404) → "No update
///   published yet" in a neutral tone — NOT a red error. Until a
///   release (tag + APK) is published in the public repo, there is
///   simply nothing to download, and no code can invent one.
/// * rate-limited / offline → the plain reason, in the error colour.
class UpdateScreen extends StatefulWidget {
  const UpdateScreen({super.key, this.knownUpdate});
  final UpdateInfo? knownUpdate;

  @override
  State<UpdateScreen> createState() => _UpdateScreenState();
}

class _UpdateScreenState extends State<UpdateScreen> {
  String? _current;
  UpdateInfo? _latest;
  bool _checking = false;
  bool _downloading = false;
  double _progress = 0;
  String? _downloadedPath;
  String? _error;
  bool _noRelease = false;

  @override
  void initState() {
    super.initState();
    _latest = widget.knownUpdate;
    _load();
  }

  Future<void> _load() async {
    final current = await AppUpdater.instance.currentVersion();
    if (!mounted) return;
    setState(() => _current = current);
    if (_latest == null) await _check();
  }

  Future<void> _check() async {
    setState(() {
      _checking = true;
      _error = null;
      _noRelease = false;
    });
    final latest = await AppUpdater.instance.checkForUpdate();
    if (!mounted) return;
    setState(() {
      _checking = false;
      _latest = latest;
      _noRelease = AppUpdater.instance.lastCheckNoRelease;
      // A failed check must say so — showing "You are up to date"
      // when GitHub was never reached hid real updates. The
      // no-release state has no error at all (see _noRelease).
      _error = latest == null && !_noRelease
          ? AppUpdater.instance.lastCheckError
          : null;
    });
  }

  Future<void> _download() async {
    final info = _latest;
    if (info == null) return;
    setState(() {
      _downloading = true;
      _progress = 0;
      _error = null;
    });
    final path = await AppUpdater.instance.downloadApk(info, (p) {
      if (mounted) setState(() => _progress = p);
    });
    if (!mounted) return;
    setState(() => _downloading = false);
    if (path == null) {
      setState(() => _error = 'Download failed. Check your connection and try again.');
    } else {
      setState(() => _downloadedPath = path);
    }
  }

  Future<void> _install() async {
    final path = _downloadedPath;
    if (path == null) return;
    final ok = await AppUpdater.instance.installApk(path);
    if (!ok && mounted) {
      showInfoSnack(context, 'Could not open the installer. Try again.');
    }
  }

  String _sizeLabel(int bytes) {
    if (bytes <= 0) return '';
    return ' · ${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final latest = _latest;
    final muted = TextStyle(color: scheme.onSurfaceVariant, fontSize: 14);
    return Scaffold(
      appBar: AppBar(title: const Text('App update')),
      body: ResponsiveCenter(
        maxWidth: 600,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  vertical: 24,
                  horizontal: 20,
                ),
                child: Column(
                  children: [
                    // Big update icon in a soft primary-tinted circle.
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: scheme.primaryContainer,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.system_update_rounded,
                        size: 36,
                        color: scheme.primary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'burak',
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 20),
                    Row(
                      children: [
                        Text('Installed', style: muted),
                        const Spacer(),
                        Text(
                          _current ?? '…',
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    const Divider(height: 24),
                    Row(
                      children: [
                        Text('Latest', style: muted),
                        const Spacer(),
                        Text(
                          latest == null
                              ? (_checking ? 'checking…' : '—')
                              : '${latest.version}${_sizeLabel(latest.sizeBytes)}',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: latest == null ? null : scheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            if (_checking) ...[
              const SizedBox(height: 24),
              const Center(child: CircularProgressIndicator()),
              const SizedBox(height: 12),
              Center(
                child: Text('Checking for updates…', style: muted),
              ),
            ],
            if (!_checking && latest == null && _error == null && !_noRelease) ...[
              const SizedBox(height: 24),
              Row(
                children: [
                  Icon(
                    Icons.check_circle_rounded,
                    color: scheme.primary,
                    size: 24,
                  ),
                  const SizedBox(width: 10),
                  const Text(
                    'You are up to date.',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.only(left: 34),
                child: Text(
                  'New releases from GitHub appear here automatically.',
                  style: muted,
                ),
              ),
            ],
            if (!_checking && latest == null && _noRelease) ...[
              const SizedBox(height: 24),
              const Text(
                'No update published yet',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                'No release is published on GitHub yet, so there is nothing to download. Publish a release (tag + APK) and check again.',
                style: muted,
              ),
            ],
            if (!_checking && latest == null && _error != null) ...[
              const SizedBox(height: 24),
              Text(
                "Couldn't check for updates.",
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: scheme.error,
                ),
              ),
              const SizedBox(height: 4),
              Text(_error!, style: const TextStyle(fontSize: 13)),
            ],
            if (latest != null) ...[
              if (latest.notes.isNotEmpty) ...[
                const SizedBox(height: 24),
                const Text(
                  "What's new",
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                Text(latest.notes),
              ],
              const SizedBox(height: 24),
              if (_downloadedPath == null) ...[
                if (_downloading) ...[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: _progress,
                      minHeight: 6,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Downloading… ${(_progress * 100).toStringAsFixed(0)}%',
                    style: muted,
                  ),
                ] else
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _download,
                      icon: const Icon(Icons.download_rounded),
                      label: Text('Download ${latest.version}'),
                    ),
                  ),
              ] else ...[
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _install,
                    icon: const Icon(Icons.install_mobile_rounded),
                    label: const Text('Install update'),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Android will ask once to allow installing from burak, then the update installs over the current app — chats and login stay as they are.',
                  style: muted,
                ),
              ],
            ],
            // Download errors only — check errors already have
            // their own block above, so they are never shown twice.
            if (_error != null && latest != null) ...[
              const SizedBox(height: 12),
              Text(_error!, style: TextStyle(color: scheme.error)),
            ],
            const SizedBox(height: 16),
            Center(
              child: TextButton.icon(
                onPressed: _checking ? null : _check,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Check again'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
