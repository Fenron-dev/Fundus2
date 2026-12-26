import 'dart:async';
import 'dart:io';
import 'package:fundus_core/fundus_core.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../app/app_settings.dart';
import '../app/vault_access.dart';
import 'library_controller.dart';

/// Backup plans and credentials belong to this installation. A copied vault
/// must not trigger writes to another machine's backup directory.
final class VaultBackups {
  VaultBackups(this.settings, this.library, this.access);
  final AppSettings settings;
  final LibraryController library;
  final VaultAccess access;
  Timer? _timer;
  bool _running = false;
  bool _disposed = false;
  FundusLibrary? _previous;
  DateTime? _retry;
  void start() {
    library.addListener(_changed);
    _changed();
    _timer = Timer.periodic(
      const Duration(minutes: 15),
      (_) => unawaited(check()),
    );
  }

  void dispose() {
    _disposed = true;
    library.removeListener(_changed);
    _timer?.cancel();
  }

  void _changed() {
    if (identical(_previous, library.library)) return;
    _previous = library.library;
    _retry = null;
    unawaited(check());
  }

  Future<void> configure(
    FundusLibrary vault, {
    required Directory folder,
    required int days,
    required int keep,
    String? password,
  }) async {
    if (![1, 7, 30].contains(days) || keep < 1 || keep > 50) {
      throw ArgumentError('Ungültiger Sicherungsplan.');
    }
    final id = vault.manifest.libraryId;
    final destination = await folder.resolveSymbolicLinks();
    final root = await vault.root.resolveSymbolicLinks();
    if (p.equals(root, destination) || p.isWithin(root, destination)) {
      throw ArgumentError('Sicherungsziel außerhalb der Bibliothek wählen.');
    }
    if (password != null && password.trim().length < 12) {
      throw ArgumentError('Mindestens zwölf Zeichen verwenden.');
    }
    if (_running) throw StateError('Eine Sicherung läuft bereits.');
    _running = true;
    try {
      await access.remember(folder.path);
      await settings.saveBackupPassword(id, password);
      await settings.updateBackup(id, {
        'root': root,
        'destination': destination,
        'directory': folder.path,
        'days': days,
        'keep': keep,
        'encrypted': password != null,
        'enabled': true,
        'last_automatic': null,
        'error': null,
        if (settings.backupState(id)['destination'] != destination ||
            settings.backupState(id)['root'] != root)
          'owned': <String>[],
      });
      _retry = null;
    } finally {
      _running = false;
    }
  }

  Future<void> disable(FundusLibrary vault) async {
    if (_running) throw StateError('Eine Sicherung läuft bereits.');
    _running = true;
    try {
      final id = vault.manifest.libraryId;
      await settings.updateBackup(id, {'enabled': false});
      await settings.saveBackupPassword(id, null);
    } finally {
      _running = false;
    }
  }

  Future<void> manual(
    FundusLibrary vault,
    File target, {
    String? password,
  }) async {
    if (_running) throw StateError('Eine Sicherung läuft bereits.');
    _running = true;
    try {
      await vault.backupTo(target, password: password);
      await settings.updateBackup(vault.manifest.libraryId, {
        'verified': DateTime.now().toUtc().toIso8601String(),
      });
    } finally {
      _running = false;
    }
  }

  Future<bool> exportAndroid(
    FundusLibrary vault,
    Directory cache, {
    String? password,
  }) async {
    if (_running) throw StateError('Eine Sicherung läuft bereits.');
    _running = true;
    try {
      final stage = await cache.createTemp('fundus-export-');
      try {
        final day = DateTime.now().toIso8601String().substring(0, 10);
        final file = File(p.join(stage.path, 'fundus-sicherung-$day.zip'));
        await vault.backupTo(file, password: password);
        const channel = MethodChannel('dev.fundus/android_storage_access');
        final saved = await channel.invokeMethod<bool>('exportBackup', {
          'path': file.path,
        });
        if (saved != true) return false;
        await settings.updateBackup(vault.manifest.libraryId, {
          'verified': DateTime.now().toUtc().toIso8601String(),
        });
        return true;
      } finally {
        await stage.delete(recursive: true);
      }
    } finally {
      _running = false;
    }
  }

  Future<void> check({DateTime? now, bool force = false}) async {
    final vault = library.library;
    if (vault == null || _disposed || _running || library.isScanning) return;
    final id = vault.manifest.libraryId;
    final plan = settings.backupState(id);
    if (plan['enabled'] != true) return;
    final at = (now ?? DateTime.now()).toUtc();
    final last = DateTime.tryParse('${plan['last_automatic']}');
    if (!force &&
        ((_retry != null && at.isBefore(_retry!)) ||
            (last != null &&
                at.difference(last) <
                    Duration(days: plan['days'] as int? ?? 1)))) {
      return;
    }
    _running = true;
    try {
      if (plan['root'] != await vault.root.resolveSymbolicLinks()) {
        await settings.updateBackup(id, {
          'error':
              'Sicherungsplan pausiert. Geänderten Bibliotheksordner über „Plan ändern“ bestätigen.',
        });
        return;
      }
      final folder = Directory(plan['directory'] as String);
      if (!await folder.exists()) await access.unlock(folder.path);
      if (!await folder.exists()) throw StateError('Ziel nicht erreichbar');
      if (await folder.resolveSymbolicLinks() != plan['destination']) {
        throw StateError('Sicherungsziel wurde geändert.');
      }
      final password = plan['encrypted'] == true
          ? settings.backupPassword(id)
          : null;
      if (plan['encrypted'] == true && (password == null || password.isEmpty)) {
        throw StateError('Passwort fehlt');
      }
      final name = 'fundus-auto-${FundusId.generate()}.zip';
      final target = File(p.join(folder.path, name));
      if (!identical(vault, library.library) || _disposed) return;
      await vault.backupTo(target, password: password);
      if (_disposed ||
          !identical(vault, library.library) ||
          await vault.root.resolveSymbolicLinks() != plan['root'] ||
          await folder.resolveSymbolicLinks() != plan['destination']) {
        return;
      }
      final previous = plan['owned'];
      final owned = [
        name,
        if (previous is List) ...previous.whereType<String>(),
      ];
      final keep = plan['keep'] as int? ?? 7;
      final stillOwned = owned.take(keep).toList();
      // Retire only recorded automatic outputs after successful restore checks.
      for (final old in owned.skip(keep)) {
        if (!RegExp(r'^fundus-auto-[a-f0-9-]{36}\.zip$').hasMatch(old)) {
          continue;
        }
        final file = File(p.join(folder.path, old));
        try {
          if (await FileSystemEntity.type(file.path, followLinks: false) ==
              FileSystemEntityType.file) {
            await file.delete();
          }
        } on FileSystemException {
          stillOwned.add(old);
        }
      }
      final stamp = at.toIso8601String();
      await settings.updateBackup(id, {
        'last_automatic': stamp,
        'verified': stamp,
        'owned': stillOwned,
        'error': stillOwned.length > keep
            ? 'Ältere Sicherungen konnten nicht entfernt werden.'
            : null,
      });
      _retry = null;
    } on Object {
      _retry = at.add(const Duration(minutes: 15));
      await settings.updateBackup(id, {
        'error':
            'Sicherung fehlgeschlagen. Ziel, freien Speicher und Schlüsselbund prüfen.',
      });
    } finally {
      _running = false;
    }
  }
}
