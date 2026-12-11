import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import '../../core/constants/app_constants.dart';
import '../../features/updater/update_dialog.dart';
import '../api/api_client.dart';

class AppUpdateInfo {
  final String version;
  final String tagName;
  final String releaseName;
  final String releaseNotes;
  final String downloadUrl;
  final int? apkSize;
  final String? publishedAt;

  AppUpdateInfo({
    required this.version,
    required this.tagName,
    required this.releaseName,
    required this.releaseNotes,
    required this.downloadUrl,
    this.apkSize,
    this.publishedAt,
  });

  factory AppUpdateInfo.fromJson(Map<String, dynamic> json) {
    return AppUpdateInfo(
      version: json['latestVersion'] ?? json['version'] ?? '',
      tagName: json['tagName'] ?? json['tag_name'] ?? '',
      releaseName: json['releaseName'] ?? json['name'] ?? '',
      releaseNotes: json['releaseNotes'] ?? json['body'] ?? '',
      downloadUrl: json['downloadUrl'] ?? json['download_url'] ?? '',
      apkSize: json['apkSize'] ?? json['apk_size'],
      publishedAt: json['publishedAt'] ?? json['published_at'],
    );
  }
}

class AppUpdateService {
  static final AppUpdateService instance = AppUpdateService._init();
  AppUpdateService._init();

  static const MethodChannel _channel = MethodChannel('com.suprimesolutions.app/updater');
  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      sendTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 15),
    ),
  );

  bool _isChecking = false;
  bool get isChecking => _isChecking;

  AppUpdateInfo? _availableUpdate;
  AppUpdateInfo? get availableUpdate => _availableUpdate;

  /// Check whether a remote version is strictly newer than the current version
  static bool isNewerVersion(String current, String remote) {
    final curBuild = current.contains('+') ? int.tryParse(current.split('+').last.trim()) : null;
    final remBuild = remote.contains('+') ? int.tryParse(remote.split('+').last.trim()) : null;

    final cleanCurrent = current.replaceAll('v', '').split('+').first.trim();
    final cleanRemote = remote.replaceAll('v', '').split('+').first.trim();

    final curParts = cleanCurrent.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final remParts = cleanRemote.split('.').map((e) => int.tryParse(e) ?? 0).toList();

    final maxLen = curParts.length > remParts.length ? curParts.length : remParts.length;
    while (curParts.length < maxLen) {
      curParts.add(0);
    }
    while (remParts.length < maxLen) {
      remParts.add(0);
    }

    for (int i = 0; i < maxLen; i++) {
      if (remParts[i] > curParts[i]) return true;
      if (remParts[i] < curParts[i]) return false;
    }

    if (remBuild != null && curBuild != null) {
      return remBuild > curBuild;
    }
    return false;
  }

  /// Check if an update is available from Backend API or GitHub Releases directly
  Future<AppUpdateInfo?> checkForUpdate({
    BuildContext? context,
    bool silent = false,
  }) async {
    if (_isChecking) return null;
    _isChecking = true;

    try {
      AppUpdateInfo? updateInfo;

      // 1. Try Backend API first
      try {
        final response = await ApiClient.instance.dio.get(
          '/app/version',
          options: Options(receiveTimeout: const Duration(seconds: 8), sendTimeout: const Duration(seconds: 8)),
        );
        if (response.statusCode == 200 && response.data != null) {
          final data = response.data;
          if (data['success'] == true && data['latestVersion'] != null) {
            updateInfo = AppUpdateInfo.fromJson(data);
          }
        }
      } catch (backendErr) {
        debugPrint('[AppUpdateService] Backend version check error: $backendErr. Falling back to GitHub.');
      }

      // 2. Check GitHub Releases directly if backend had no update or returned older version
      if (updateInfo == null || !isNewerVersion(AppConstants.appVersion, updateInfo.version)) {
        try {
          final ghResponse = await _dio.get(
            'https://api.github.com/repos/suprimesolution2000-art/Suprime-Solutions/releases/latest',
            options: Options(
              headers: {'Accept': 'application/vnd.github.v3+json'},
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 10),
              sendTimeout: const Duration(seconds: 10),
            ),
          );

          if (ghResponse.statusCode == 200 && ghResponse.data != null) {
            final data = ghResponse.data;
            final tagName = (data['tag_name'] ?? '').toString();
            final version = tagName.replaceAll(RegExp(r'^v'), '');
            final assets = (data['assets'] as List?) ?? [];
            final apkAsset = assets.cast<dynamic>().firstWhere(
              (a) => a is Map && (a['name'] ?? '').toString().endsWith('.apk') && a['state'] == 'uploaded',
              orElse: () => null,
            );

            if (apkAsset != null) {
              final ghInfo = AppUpdateInfo(
                version: version,
                tagName: tagName,
                releaseName: data['name'] ?? 'Version $version',
                releaseNotes: data['body'] ?? '',
                downloadUrl: apkAsset['browser_download_url'] ?? '',
                apkSize: apkAsset['size'] is num ? (apkAsset['size'] as num).toInt() : int.tryParse(apkAsset['size']?.toString() ?? ''),
                publishedAt: data['published_at'],
              );
              if (isNewerVersion(AppConstants.appVersion, ghInfo.version)) {
                updateInfo = ghInfo;
              }
            }
          }
        } catch (ghErr) {
          debugPrint('[AppUpdateService] GitHub API releases check error: $ghErr');
        }
      }

      // 2b. Final fallback: follow github.com /releases/latest redirect (zero API rate limit)
      if (updateInfo == null || !isNewerVersion(AppConstants.appVersion, updateInfo.version)) {
        try {
          final webRes = await _dio.head(
            'https://github.com/suprimesolution2000-art/Suprime-Solutions/releases/latest',
            options: Options(
              followRedirects: false,
              validateStatus: (status) => status != null && status < 400,
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 10),
            ),
          );
          final loc = webRes.headers.value('location') ?? '';
          final tagMatch = RegExp(r'/releases/tag/([^/?#]+)').firstMatch(loc);
          if (tagMatch != null) {
            final tagName = tagMatch.group(1)!.trim();
            final version = tagName.replaceAll(RegExp(r'^v'), '');
            if (isNewerVersion(AppConstants.appVersion, version)) {
              updateInfo = AppUpdateInfo(
                version: version,
                tagName: tagName,
                releaseName: 'Suprime Solutions $tagName',
                releaseNotes: 'New update available with performance improvements and fixes.',
                downloadUrl: 'https://github.com/suprimesolution2000-art/Suprime-Solutions/releases/download/$tagName/Suprime_Solutions_$tagName.apk',
              );
            }
          }
        } catch (webErr) {
          debugPrint('[AppUpdateService] GitHub web redirect check error: $webErr');
        }
      }

      // 3. Evaluate if update is newer
      if (updateInfo != null && isNewerVersion(AppConstants.appVersion, updateInfo.version)) {
        _availableUpdate = updateInfo;
        if (context != null && context.mounted) {
          UpdateDialog.show(context, updateInfo);
        }
        return updateInfo;
      } else {
        _availableUpdate = null;
        if (!silent && context != null && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('You are on the latest version (v${AppConstants.appVersion})'),
              backgroundColor: Colors.green.shade700,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
        return null;
      }
    } catch (e) {
      debugPrint('[AppUpdateService] General error checking updates: $e');
      if (!silent && context != null && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not check for updates. Please check your connection.'),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return null;
    } finally {
      _isChecking = false;
    }
  }

  /// Check if Android allows installing unknown apps
  Future<bool> canRequestPackageInstalls() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final bool canInstall = await _channel.invokeMethod('canRequestPackageInstalls') ?? false;
      return canInstall;
    } catch (_) {
      return false;
    }
  }

  /// Open Android settings to enable install unknown apps for Suprime Solutions
  Future<void> openInstallPermissionSettings() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('openInstallPermissionSettings');
    } catch (e) {
      debugPrint('[AppUpdateService] Failed to open install permission settings: $e');
    }
  }

  /// Download APK with progress and launch installer
  Future<void> downloadAndInstall(
    AppUpdateInfo info, {
    required Function(int received, int total) onProgress,
    CancelToken? cancelToken,
  }) async {
    if (kIsWeb || !Platform.isAndroid) {
      throw UnsupportedError('In-app updates are only supported on Android devices.');
    }

    final tempDir = await getTemporaryDirectory();
    final safeVersion = info.version.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '_');
    final savePath = '${tempDir.path}/Suprime_Solutions_$safeVersion.apk';
    final targetFile = File(savePath);

    // Clean up older cached APKs so stale artifacts never accumulate
    try {
      await for (final entity in tempDir.list()) {
        if (entity is File &&
            entity.path.endsWith('.apk') &&
            entity.path.contains('Suprime_Solutions_') &&
            entity.path != savePath) {
          try { await entity.delete(); } catch (_) {}
        }
      }
    } catch (_) {}

    Future<bool> isValidApkFile(File file) async {
      if (!await file.exists()) return false;
      final fileLength = await file.length();
      if (fileLength <= 1000000) return false;
      if (info.apkSize != null && info.apkSize! > 1000000 && fileLength != info.apkSize) {
        return false;
      }
      // Verify standard Android APK / ZIP magic bytes ('PK')
      try {
        final raf = await file.open();
        final header = await raf.read(2);
        await raf.close();
        return header.length == 2 && header[0] == 0x50 && header[1] == 0x4B;
      } catch (_) {
        return false;
      }
    }

    // If file already exists and passes integrity & size verification, install immediately
    if (await targetFile.exists()) {
      if (info.apkSize != null && info.apkSize! > 1000000 && await isValidApkFile(targetFile)) {
        final fileLength = await targetFile.length();
        onProgress(fileLength, fileLength);
        await _installApk(savePath);
        return;
      } else {
        try { await targetFile.delete(); } catch (_) {}
      }
    }

    // Build prioritized list of download URLs pinned to the exact release tag
    final effectiveTag = info.tagName.isNotEmpty
        ? (info.tagName.startsWith('v') ? info.tagName : 'v${info.tagName}')
        : (info.version.isNotEmpty ? 'v${info.version.replaceAll(RegExp(r"^v"), "")}' : '');

    final List<String> candidateUrls = [];
    void addCandidate(String url) {
      if (url.isNotEmpty && !candidateUrls.contains(url)) {
        candidateUrls.add(url);
      }
    }

    final backendDownloadUrl = effectiveTag.isNotEmpty
        ? '${ApiClient.instance.baseUrl}/app/download?tag=${Uri.encodeComponent(effectiveTag)}'
        : '${ApiClient.instance.baseUrl}/app/download';

    if (info.downloadUrl.isNotEmpty && info.downloadUrl.contains('/api/app/download')) {
      final pinnedUrl = (effectiveTag.isNotEmpty && !info.downloadUrl.contains('tag='))
          ? '${info.downloadUrl}${info.downloadUrl.contains('?') ? '&' : '?'}tag=${Uri.encodeComponent(effectiveTag)}'
          : info.downloadUrl;
      addCandidate(pinnedUrl);
      if (effectiveTag.isNotEmpty) {
        addCandidate('https://github.com/suprimesolution2000-art/Suprime-Solutions/releases/download/$effectiveTag/Suprime_Solutions_$effectiveTag.apk');
      }
    } else {
      // Request tag-pinned backend CDN redirect first, then direct release asset URL
      addCandidate(backendDownloadUrl);
      if (info.downloadUrl.isNotEmpty) {
        addCandidate(info.downloadUrl);
      }
    }

    Object? lastError;
    bool downloadSuccess = false;

    for (final url in candidateUrls) {
      try {
        debugPrint('[AppUpdateService] Attempting APK download from: $url');
        await _dio.download(
          url,
          savePath,
          cancelToken: cancelToken,
          options: Options(
            followRedirects: true,
            maxRedirects: 5,
            receiveTimeout: const Duration(seconds: 90),
            sendTimeout: const Duration(seconds: 30),
          ),
          onReceiveProgress: (received, total) {
            onProgress(received, total > 0 ? total : (info.apkSize ?? 0));
          },
        );

        final downloadedFile = File(savePath);
        if (await isValidApkFile(downloadedFile)) {
          downloadSuccess = true;
          break;
        } else {
          final actualLen = await downloadedFile.exists() ? await downloadedFile.length() : 0;
          lastError = Exception('Downloaded APK integrity check failed ($actualLen bytes vs expected ${info.apkSize}).');
          debugPrint('[AppUpdateService] Invalid/mismatched APK from $url: $lastError');
          if (await downloadedFile.exists()) {
            try { await downloadedFile.delete(); } catch (_) {}
          }
        }
      } catch (err) {
        lastError = err;
        debugPrint('[AppUpdateService] Download failed from $url: $err');
        if (cancelToken != null && cancelToken.isCancelled) {
          rethrow;
        }
        // Clean up partial file before retrying next URL
        if (await targetFile.exists()) {
          try { await targetFile.delete(); } catch (_) {}
        }
      }
    }

    if (!downloadSuccess) {
      throw lastError ?? Exception('Failed to download update APK from all available sources.');
    }

    // Trigger installation
    await _installApk(savePath);
  }

  Future<void> _installApk(String filePath) async {
    try {
      await _channel.invokeMethod('installApk', {'filePath': filePath});
    } catch (e) {
      debugPrint('[AppUpdateService] Error triggering native APK installer: $e');
      rethrow;
    }
  }
}
