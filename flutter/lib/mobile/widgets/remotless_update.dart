// Remotless in-app update for Android (sideloaded APK).
//
// The newer version comes from app.remotless.com/api/downloads through Rust
// (`remotless-update`), which only returns an https file on our own server with its size and
// SHA-256. The APK is downloaded into the app's cache, checked, and handed to Android's
// installer ("install_apk" in MainActivity). Android installs it over this app only when it is
// signed with the same key, so a wrong file can never replace Remotless.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../models/platform_model.dart';
import '../../models/state_model.dart';

class _Release {
  final String version, url, file, sha256;
  final int size;
  _Release(this.version, this.url, this.file, this.size, this.sha256);
}

Future<void> startRemotlessUpdate(BuildContext context) async {
  if (!isAndroid) {
    // iPhone: the App Store installs updates; elsewhere the download page has the file.
    await launchUrl(Uri.parse(kRemotlessDownloadUrl),
        mode: LaunchMode.externalApplication);
    return;
  }
  bool fromPlay = false;
  try {
    fromPlay =
        await gFFI.invokeMethodWithResult<bool>('installed_from_play') ?? false;
  } catch (_) {}
  if (fromPlay) {
    // Google Play installs: Play delivers the update (signed with Google's key).
    await launchUrl(
        Uri.parse('https://play.google.com/store/apps/details?id=com.remotless.app'),
        mode: LaunchMode.externalApplication);
    return;
  }
  final info = await bind.mainGetCommon(key: 'remotless-update');
  if (info.isEmpty) {
    showToast('Remotless is up to date');
    stateGlobal.updateUrl.value = '';
    return;
  }
  _Release release;
  try {
    if (info.startsWith('error:')) throw info.substring(6);
    final m = jsonDecode(info) as Map<String, dynamic>;
    release = _Release(m['version'] as String, m['url'] as String,
        m['file'] as String, (m['size'] as num).toInt(), m['sha256'] as String);
    if (!release.url.startsWith('https://') || !release.file.endsWith('.apk')) {
      throw 'invalid update';
    }
  } catch (e) {
    _fallback(context, 'Could not check for the update: $e');
    return;
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _UpdateDialog(release),
  );
}

void _fallback(BuildContext context, String message) {
  showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Update'),
      content: Text('$message\n\nYou can also download it from the website.'),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        TextButton(
          onPressed: () {
            Navigator.pop(ctx);
            launchUrl(Uri.parse(kRemotlessDownloadUrl),
                mode: LaunchMode.externalApplication);
          },
          child: const Text('Open download page'),
        ),
      ],
    ),
  );
}

class _UpdateDialog extends StatefulWidget {
  final _Release release;
  const _UpdateDialog(this.release);
  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  double? _progress;
  String _status = '';
  String? _error;
  File? _apk;
  bool _cancelled = false;
  http.Client? _client;

  @override
  void initState() {
    super.initState();
    _download();
  }

  @override
  void dispose() {
    _cancelled = true;
    _client?.close();
    super.dispose();
  }

  Future<void> _download() async {
    final r = widget.release;
    setState(() {
      _status = 'Downloading Remotless ${r.version}…';
      _progress = 0;
      _error = null;
    });
    try {
      final dir = Directory('${(await getTemporaryDirectory()).path}/updates');
      if (await dir.exists()) await dir.delete(recursive: true);
      await dir.create(recursive: true);
      final file = File('${dir.path}/${r.file}');
      _client = http.Client();
      final resp = await _client!.send(http.Request('GET', Uri.parse(r.url)));
      if (resp.statusCode != 200) throw 'download failed (HTTP ${resp.statusCode})';
      final sink = file.openWrite();
      var received = 0;
      try {
        await for (final chunk in resp.stream) {
          if (_cancelled) throw 'cancelled';
          received += chunk.length;
          if (received > r.size) throw 'the file is larger than published';
          sink.add(chunk);
          if (mounted) setState(() => _progress = received / r.size);
        }
      } finally {
        await sink.close();
      }
      if (received != r.size) throw 'the download is incomplete';
      if (mounted) setState(() => _status = 'Checking the file…');
      final digest = await sha256.bind(file.openRead()).first;
      if (digest.toString() != r.sha256.toLowerCase()) {
        await file.delete();
        throw 'the file does not match the published one';
      }
      _apk = file;
      await _install();
    } catch (e) {
      if (_cancelled) return;
      if (mounted) setState(() => _error = 'Update failed: $e');
    } finally {
      _client?.close();
      _client = null;
    }
  }

  Future<void> _install() async {
    final apk = _apk;
    if (apk == null) return;
    final String? res;
    try {
      res = await gFFI.invokeMethodWithResult<String>('install_apk', apk.path);
    } catch (e) {
      if (mounted) setState(() => _error = 'Android did not open the installer: $e');
      return;
    }
    if (!mounted) return;
    if (res == 'need_permission') {
      setState(() {
        _progress = 1;
        _status =
            'Allow Remotless to install apps in the screen that opened, then come back and tap Install.';
      });
    } else if (res == 'ok') {
      setState(() {
        _progress = 1;
        _status = 'Tap Install on the Android screen to finish the update.';
      });
    } else {
      setState(() => _error = 'Android did not open the installer.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.release;
    return AlertDialog(
      title: Text('Update to Remotless ${r.version}'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        if (_error == null) ...[
          LinearProgressIndicator(value: _progress),
          const SizedBox(height: 12),
          Text(_status),
        ] else
          Text(_error!),
      ]),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(_apk == null && _error == null ? 'Cancel' : 'Close'),
        ),
        if (_error != null)
          TextButton(onPressed: _download, child: const Text('Try again')),
        if (_error == null && _apk != null)
          TextButton(onPressed: _install, child: const Text('Install')),
      ],
    );
  }
}
