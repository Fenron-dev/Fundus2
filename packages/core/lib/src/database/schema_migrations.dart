part of 'fundus_database.dart';

extension _SchemaMigrations on FundusDatabase {
  void _initialize({bool readOnly = false}) {
    _database.execute('PRAGMA foreign_keys = ON');
    _database.execute('PRAGMA busy_timeout = 5000');
    final current = _database.userVersion;
    if (current > FundusDatabase.schemaVersion) {
      throw StateError(
        'Datenbankschema $current ist neuer als unterstütztes Schema ${FundusDatabase.schemaVersion}.',
      );
    }
    if (current == 0) {
      if (readOnly) {
        throw StateError(
          'Eine neue Bibliothek kann nicht schreibgeschützt geöffnet werden.',
        );
      }
      _migrateToVersion1();
    }
    if (_database.userVersion == 1 && !readOnly) _migrateToVersion2();
    if (_database.userVersion == 2 && !readOnly) _migrateToVersion3();
    if (_database.userVersion == 3 && !readOnly) _migrateToVersion4();
    if (_database.userVersion == 4 && !readOnly) _migrateToVersion5();
    if (_database.userVersion == 5 && !readOnly) _migrateToVersion6();
    if (_database.userVersion == 6 && !readOnly) _migrateToVersion7();
    if (_database.userVersion == 7 && !readOnly) _migrateToVersion8();
    if (_database.userVersion == 8 && !readOnly) _migrateToVersion9();
    if (_database.userVersion == 9 && !readOnly) _migrateToVersion10();
    if (_database.userVersion == 10 && !readOnly) _migrateToVersion11();
    if (_database.userVersion == 11 && !readOnly) _migrateToVersion12();
    if (_database.userVersion == 12 && !readOnly) _migrateToVersion13();
    if (_database.userVersion == 13 && !readOnly) _migrateToVersion14();
    if (_database.userVersion == 14 && !readOnly) _migrateToVersion15();
    if (_database.userVersion == 15 && !readOnly) _migrateToVersion16();
    if (_database.userVersion == 16 && !readOnly) _migrateToVersion17();
    if (_database.userVersion == 17 && !readOnly) _migrateToVersion18();
    if (_database.userVersion == 18 && !readOnly) _migrateToVersion19();
    if (_database.userVersion == 19 && !readOnly) _migrateToVersion20();
    if (_database.userVersion == 20 && !readOnly) _migrateToVersion21();
    if (_database.userVersion == 21 && !readOnly) _migrateToVersion22();
    if (_database.userVersion == 22 && !readOnly) _migrateToVersion23();
    if (_database.userVersion == 23 && !readOnly) _migrateToVersion24();
    if (_database.userVersion == 24 && !readOnly) _migrateToVersion25();
    if (_database.userVersion == 25 && !readOnly) _migrateToVersion26();
    if (_database.userVersion == 26 && !readOnly) _migrateToVersion27();
    if (_database.userVersion == 27 && !readOnly) _migrateToVersion28();
    if (_database.userVersion == 28 && !readOnly) _migrateToVersion29();
    if (_database.userVersion == 29 && !readOnly) _migrateToVersion30();
  }

  void _migrateToVersion30() {
    transaction(() {
      _database.execute('''CREATE TABLE IF NOT EXISTS deleted_marks(
        work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
        user_id TEXT NOT NULL, mark_id TEXT NOT NULL, version TEXT NOT NULL,
        deleted_at INTEGER NOT NULL, snapshot TEXT,
        PRIMARY KEY(work_id,user_id,mark_id))''');
      // Coalesce updates per work without reusing a revision after removal.
      _database.execute('''CREATE TABLE IF NOT EXISTS annotation_changes(
        revision INTEGER PRIMARY KEY AUTOINCREMENT, work_id TEXT NOT NULL,
        user_id TEXT NOT NULL, UNIQUE(work_id,user_id))''');
      _database.execute(
        'CREATE INDEX IF NOT EXISTS annotation_changes_profile ON annotation_changes(user_id,revision)',
      );
      for (final table in [
        'bookmarks',
        'notes',
        'ratings',
        'rating_deletions',
        'deleted_marks',
      ]) {
        if (!tableExists(table)) continue;
        _database.execute(
          '''INSERT OR IGNORE INTO annotation_changes(work_id,user_id)
          SELECT DISTINCT work_id,user_id FROM $table WHERE work_id IS NOT NULL''',
        );
        for (final action in ['INSERT', 'UPDATE', 'DELETE']) {
          final row = action == 'DELETE' ? 'OLD' : 'NEW';
          _database.execute(
            '''CREATE TRIGGER IF NOT EXISTS track_${table}_$action
            AFTER $action ON $table WHEN $row.work_id IS NOT NULL BEGIN
            INSERT INTO annotation_changes(work_id,user_id) VALUES($row.work_id,$row.user_id)
            ON CONFLICT(work_id,user_id) DO UPDATE SET revision=excluded.revision;
            END''',
          );
        }
      }
      _database.userVersion = 30;
    });
  }

  void _migrateToVersion29() {
    transaction(() {
      if (tableExists('ratings') &&
          tableExists('works') &&
          tableExists('files')) {
        // SQLite considers NULLs distinct in the old compound constraint.
        _database.execute('''
          DELETE FROM ratings WHERE id IN (
            SELECT id FROM (
              SELECT id, row_number() OVER (
                PARTITION BY work_id, user_id ORDER BY updated_at DESC, rowid DESC
              ) AS rank FROM ratings WHERE file_id IS NULL
            ) WHERE rank > 1
          )
        ''');
        _database.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS work_vote ON ratings(work_id,user_id) WHERE file_id IS NULL',
        );
        // A removed episode must never become a vote for its parent.
        if (tableExists('files')) {
          _database.execute(
            '''CREATE TRIGGER IF NOT EXISTS remove_file_votes
            BEFORE DELETE ON files BEGIN DELETE FROM ratings WHERE file_id=OLD.id; END''',
          );
        }
      }
      _database.execute('''CREATE TABLE IF NOT EXISTS rating_deletions(
          work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
          file_key TEXT NOT NULL, user_id TEXT NOT NULL, updated_at INTEGER NOT NULL,
          PRIMARY KEY(work_id,file_key,user_id))''');
      _database.userVersion = 29;
    });
  }

  /// Podcast subscriptions: which shows fetch their new episodes.
  void _migrateToVersion28() {
    transaction(() {
      _database.execute(
        'CREATE TABLE IF NOT EXISTS podcast_subscriptions ('
        'work_id TEXT PRIMARY KEY REFERENCES works(id) ON DELETE CASCADE, '
        'feed_url TEXT NOT NULL, '
        'subscribed_at INTEGER NOT NULL, '
        'keep_latest INTEGER NOT NULL DEFAULT 0, '
        'last_checked_at INTEGER, '
        'last_error TEXT, '
        'seen_json TEXT NOT NULL DEFAULT \'[]\')',
      );
      _database.userVersion = 28;
    });
  }

  /// Bounds the progress history and remembers pruned operation ids.
  void _migrateToVersion27() {
    transaction(() {
      _database.execute(
        'CREATE TABLE IF NOT EXISTS progress_operations ('
        'operation_id TEXT PRIMARY KEY, seen_at INTEGER NOT NULL) '
        'WITHOUT ROWID',
      );
      _database.execute(
        'CREATE INDEX IF NOT EXISTS progress_operations_seen_lookup '
        'ON progress_operations (seen_at)',
      );
      if (tableExists('progress_revisions') &&
          columnExists('progress_revisions', 'operation_id')) {
        final now = DateTime.now().millisecondsSinceEpoch;
        // Rows older than the memory window are not worth remembering: no
        // retry of them is still on its way.
        _pruneProgressRevisions(
          now: now,
          rememberSince:
              now - FundusDatabase.progressOperationMemory.inMilliseconds,
        );
      }
      _database.userVersion = 27;
    });
  }

  void _migrateToVersion26() {
    transaction(() {
      _database.execute(
        'ALTER TABLE metadata_history_state ADD COLUMN policy_json TEXT',
      );
      _database.execute(
        'CREATE TABLE metadata_image_refs ('
        'work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE, '
        'role TEXT NOT NULL CHECK(role IN (\'cover\', \'backdrop\', \'generated\')), '
        'selected_path TEXT, managed_path TEXT, state_json TEXT, '
        'PRIMARY KEY(work_id, role))',
      );
      _database.execute(
        'CREATE INDEX metadata_image_refs_managed_path_lookup '
        'ON metadata_image_refs(managed_path)',
      );
      _database.userVersion = 26;
    });
  }

  void _migrateToVersion25() {
    transaction(() {
      _database.execute(
        'CREATE TABLE metadata_history_batches ('
        'sequence INTEGER PRIMARY KEY AUTOINCREMENT, batch_id TEXT NOT NULL UNIQUE, '
        'batch_json TEXT NOT NULL, byte_count INTEGER NOT NULL CHECK(byte_count >= 0))',
      );
      _database.execute(
        'CREATE TABLE metadata_history_state ('
        'id INTEGER PRIMARY KEY CHECK(id = 1), initialized INTEGER NOT NULL DEFAULT 0, '
        'revision INTEGER NOT NULL DEFAULT 0, exported_revision INTEGER NOT NULL DEFAULT 0)',
      );
      _database.execute('INSERT INTO metadata_history_state (id) VALUES (1)');
      _database.userVersion = 25;
    });
  }

  void _migrateToVersion24() {
    transaction(() {
      if (tableExists('files') &&
          !columnExists('files', 'publication_manifest_json')) {
        _database.execute(
          'ALTER TABLE files ADD COLUMN publication_manifest_json TEXT',
        );
      }
      _database.userVersion = 24;
    });
  }

  void _migrateToVersion23() {
    transaction(() {
      const indexes = {
        'work_files': 'file_id',
        'work_people': 'person_id',
        'work_tags': 'tag_id',
        'bookmarks': 'work_id',
        'notes': 'work_id',
        'play_events': 'work_id',
        'playlist_items': 'work_id',
      };
      for (final entry in indexes.entries) {
        if (tableExists(entry.key) && columnExists(entry.key, entry.value)) {
          _database.execute(
            'CREATE INDEX IF NOT EXISTS ${entry.key}_${entry.value}_lookup '
            'ON ${entry.key} (${entry.value})',
          );
        }
      }
      _database.execute(
        'CREATE TABLE IF NOT EXISTS catalogue_revision '
        '(id INTEGER PRIMARY KEY CHECK(id = 1), revision INTEGER NOT NULL)',
      );
      _database.execute(
        'INSERT OR IGNORE INTO catalogue_revision VALUES (1, 0)',
      );
      for (final table in [
        'works',
        'files',
        'work_files',
        'work_tags',
        'file_details',
        'work_properties',
        'property_definitions',
        'tags',
        'people',
        'work_people',
      ]) {
        if (!tableExists(table)) continue;
        for (final event in ['INSERT', 'UPDATE', 'DELETE']) {
          _database.execute(
            'CREATE TRIGGER IF NOT EXISTS catalogue_${table}_$event '
            'AFTER $event ON $table BEGIN UPDATE catalogue_revision SET revision = revision + 1 WHERE id = 1; END',
          );
        }
      }
      _database.userVersion = 23;
    });
  }

  void _migrateToVersion1() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      for (final statement in _version1Statements) {
        _database.execute(statement);
      }
      _database.userVersion = 1;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _migrateToVersion2() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      _database.execute(
        'ALTER TABLE progress_revisions ADD COLUMN operation_id TEXT',
      );
      _database.execute(
        'CREATE UNIQUE INDEX progress_revisions_operation_idx ON progress_revisions(operation_id)',
      );
      _database.userVersion = 2;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _migrateToVersion3() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      _database.execute(
        'ALTER TABLE works ADD COLUMN generated_cover_path TEXT',
      );
      _database.userVersion = 3;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _migrateToVersion4() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (tableExists('playback_sessions') &&
          !columnExists('playback_sessions', 'revision')) {
        _database.execute(
          'ALTER TABLE playback_sessions ADD COLUMN revision INTEGER NOT NULL DEFAULT 1',
        );
      }
      _database.userVersion = 4;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _migrateToVersion5() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (tableExists('files')) {
        const columns = {
          'container': 'TEXT',
          'audio_codec': 'TEXT',
          'codec_profile': 'TEXT',
          'audio_channels': 'INTEGER',
          'sample_rate_hz': 'INTEGER',
        };
        for (final entry in columns.entries) {
          if (!columnExists('files', entry.key)) {
            _database.execute(
              'ALTER TABLE files ADD COLUMN ${entry.key} ${entry.value}',
            );
          }
        }
      }
      _database.userVersion = 5;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _migrateToVersion6() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (tableExists('progress')) {
        const columns = {
          'position_schema_version': 'INTEGER NOT NULL DEFAULT 1',
          'chapter_id': 'TEXT',
          'element_id': 'TEXT',
          'scroll_offset': 'REAL',
        };
        for (final entry in columns.entries) {
          if (!columnExists('progress', entry.key)) {
            _database.execute(
              'ALTER TABLE progress ADD COLUMN ${entry.key} ${entry.value}',
            );
          }
        }
      }
      _database.userVersion = 6;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _migrateToVersion7() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (tableExists('files') &&
          !columnExists('files', 'video_episode_json')) {
        _database.execute(
          'ALTER TABLE files ADD COLUMN video_episode_json TEXT',
        );
      }
      _database.userVersion = 7;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Origin becomes a property of the row.
  ///
  /// Three things change at once because they only make sense together: a
  /// `sources` table (the locally opened vault is a source too, not a special
  /// case), an `availability` column on files and works, and the end of the
  /// path as an identity — `files.path` and `works.source_path` lose their
  /// UNIQUE constraint in favour of one that is unique per source. Dropping an
  /// inline UNIQUE means rebuilding the table, which is why this migration is
  /// longer than the ones before it.
  void _migrateToVersion8() {
    // Foreign keys are switched off around a table rebuild, as the SQLite
    // manual prescribes; a pragma inside a transaction would be ignored.
    _database.execute('PRAGMA foreign_keys = OFF');
    // The rename step reparses the whole schema; without this the freshly
    // dropped table would make sibling foreign keys look dangling.
    _database.execute('PRAGMA legacy_alter_table = ON');
    _database.execute('BEGIN IMMEDIATE');
    try {
      for (final statement in _version8Statements) {
        _database.execute(statement);
      }
      if (tableExists('files') && !columnExists('files', 'source_id')) {
        _rebuildFilesForSources();
      }
      if (tableExists('works') && !columnExists('works', 'source_id')) {
        _rebuildWorksForSources();
      }
      _database.userVersion = 8;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    } finally {
      _database.execute('PRAGMA legacy_alter_table = OFF');
      _database.execute('PRAGMA foreign_keys = ON');
    }
    final violations = _database.select('PRAGMA foreign_key_check');
    if (violations.isNotEmpty) {
      throw StateError(
        'Migration auf Schema 8 hat ${violations.length} verwaiste '
        'Verweise hinterlassen.',
      );
    }
  }

  /// A position that lost a comparison is kept instead of dropped.
  ///
  /// Two devices with different positions used to end with one of them
  /// winning silently and the other being gone. What was lost is exactly what
  /// somebody would want to be asked about, so the other side is now written
  /// down as an open question and asked at the moment it matters — when the
  /// work is opened.
  void _migrateToVersion9() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      for (final statement in _version9Statements) {
        _database.execute(statement);
      }
      _database.userVersion = 9;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// A wide picture beside the upright one.
  ///
  /// A poster is 2:3 and a stage is 21:9, so the big places in the app had to
  /// blow the cover up and blur it. The services that know a film also know
  /// its backdrop, and one column is all it takes to keep it.
  void _migrateToVersion10() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      // A fixture from an old version need not carry every table.
      if (tableExists('works') && !columnExists('works', 'backdrop_path')) {
        _database.execute('ALTER TABLE works ADD COLUMN backdrop_path TEXT');
      }
      _database.userVersion = 10;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// One file of a work, marked as done by hand.
  ///
  /// The position table holds one place per work, which is the right shape
  /// for „wo war ich" and the wrong one for „Folge 3 habe ich gesehen". A
  /// series is watched out of order, an episode is skipped, a podcast is
  /// caught up on — none of that is a position, all of it is a fact about one
  /// file.
  void _migrateToVersion11() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      for (final statement in _version11Statements) {
        _database.execute(statement);
      }
      _database.userVersion = 11;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// What one file of a work is about.
  ///
  /// A podcast episode has a text, a date and a proper title, and none of it
  /// is in the file: it lives in the show's feed. Kept per file rather than
  /// per work, because that is what it describes.
  void _migrateToVersion12() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      for (final statement in _version12Statements) {
        _database.execute(statement);
      }
      _database.userVersion = 12;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// The works somebody keeps coming back to.
  ///
  /// A table rather than a flag in the metadata: a favourite is a statement
  /// by a person about a work, and metadata is what the work says about
  /// itself. It also leaves room for the second person on the same vault.
  void _migrateToVersion13() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      for (final statement in _version13Statements) {
        _database.execute(statement);
      }
      _database.userVersion = 13;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// A line in a list may name one file.
  ///
  /// An album is one work with a dozen tracks; a playlist of albums is not
  /// what anybody means by a playlist. The column stays empty for a whole
  /// work, which is what a reading list is made of.
  void _migrateToVersion14() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (tableExists('playlist_items') &&
          !columnExists('playlist_items', 'file_id')) {
        _database.execute('ALTER TABLE playlist_items ADD COLUMN file_id TEXT');
      }
      _database.userVersion = 14;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Ein Stand je Datei, nicht nur je Werk.
  ///
  /// Ein Hörbuch wird von vorn nach hinten gehört — ein Stand genügt. Eine
  /// Podcast-Folge ist dagegen für sich: man hört eine Stunde davon, hört
  /// zwischendurch eine andere und kommt zurück. Ein einziger Stand pro Werk
  /// vergisst dabei jedes Mal, wo man in der anderen Folge war.
  void _migrateToVersion15() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      for (final statement in _version15Statements) {
        _database.execute(statement);
      }
      _database.userVersion = 15;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _migrateToVersion16() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      // Ältere Bibliotheken haben die Tabellen teils gar nicht: dann werden
      // sie angelegt, statt eine Spalte an etwas zu hängen, das es nicht gibt.
      if (!tableExists('people')) {
        _database.execute(_peopleTable);
      } else if (!columnExists('people', 'image_path')) {
        _database.execute('ALTER TABLE people ADD COLUMN image_path TEXT');
      }
      if (!tableExists('work_people')) {
        _database.execute(_workPeopleTable);
      }
      _database.userVersion = 16;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Schema 17: Eigenschaften und Schlagwörter können geschützt sein.
  ///
  /// Ein Schlagwort kann selbst verraten, was es kennzeichnet. Bisher war der
  /// Schutz eine Eigenschaft des Werks; er muss auch eine des Wortes sein
  /// können, sonst steht es bei geschlossenem Schloss in Filtern und
  /// Vorschlägen.
  void _migrateToVersion17() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      // Wie bei Schema 16: ältere Bibliotheken haben die Tabellen teils gar
      // nicht. Dann werden sie angelegt, statt eine Spalte an etwas zu hängen,
      // das es nicht gibt.
      if (!tableExists('tags')) {
        _database.execute(
          'CREATE TABLE tags (id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, '
          'color TEXT, protected INTEGER NOT NULL DEFAULT 0)',
        );
      } else if (!columnExists('tags', 'protected')) {
        _database.execute(
          'ALTER TABLE tags ADD COLUMN protected INTEGER NOT NULL DEFAULT 0',
        );
      }
      if (!tableExists('property_definitions')) {
        _database.execute(
          'CREATE TABLE property_definitions ('
          'id TEXT PRIMARY KEY, media_kind TEXT NOT NULL, name TEXT NOT NULL, '
          'value_type TEXT NOT NULL, options_json TEXT, '
          'protected INTEGER NOT NULL DEFAULT 0, '
          'position INTEGER NOT NULL DEFAULT 0, UNIQUE (media_kind, name))',
        );
      } else {
        if (!columnExists('property_definitions', 'protected')) {
          _database.execute(
            'ALTER TABLE property_definitions '
            'ADD COLUMN protected INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (!columnExists('property_definitions', 'position')) {
          _database.execute(
            'ALTER TABLE property_definitions '
            'ADD COLUMN position INTEGER NOT NULL DEFAULT 0',
          );
        }
      }
      _database.userVersion = 17;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Schema 18: Rollen sind Daten, keine Fallunterscheidung.
  ///
  /// Wer an einem Werk beteiligt ist, kam bisher mit der Rollenbezeichnung des
  /// Anbieters — `Actor`, `Darsteller`, `Directing · Director` — und wurde in
  /// der Oberfläche über eine Kette von Vergleichen auf eine deutsche
  /// Überschrift gebracht. Das ließ sich weder ergänzen noch umbenennen, und
  /// eine Rolle, die kein Anbieter kennt, gab es nicht.
  void _migrateToVersion18() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (!tableExists('person_roles')) {
        _database.execute(_personRolesTable);
        for (var index = 0; index < _builtInRoles.length; index++) {
          final role = _builtInRoles[index];
          _database.execute(
            'INSERT INTO person_roles (id, name, aliases_json, position) '
            'VALUES (?, ?, ?, ?)',
            [FundusId.generate(), role.name, jsonEncode(role.aliases), index],
          );
        }
      }
      _database.userVersion = 18;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Schema 19: woher eine Beteiligung kommt.
  ///
  /// Urheber und Sprecher standen bisher nur in `metadata_json` und wurden nie
  /// zu Personen. Die Werkseite half sich damit, dass sie ersatzweise die
  /// Namen aus den Dateien zeigte, wenn keine Besetzung da war — eine Person
  /// war das aber nicht: kein Bild, keine Rolle, keine eigene Seite, keine
  /// externen Kennungen.
  ///
  /// Beides in eine Tabelle zu legen braucht die Unterscheidung, woher eine
  /// Zeile kommt. Eine Besetzung vom Abgleich ist genauer und darf die aus den
  /// Dateien abgeleitete ersetzen; umgekehrt nicht.
  void _migrateToVersion19() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (!tableExists('work_people')) {
        _database.execute(_workPeopleTable);
      } else if (!columnExists('work_people', 'source')) {
        // Was schon dasteht, kam vom Abgleich — das war der einzige Weg.
        _database.execute(
          "ALTER TABLE work_people ADD COLUMN source TEXT NOT NULL "
          "DEFAULT 'provider'",
        );
      }
      _database.userVersion = 19;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Schema 20: persönliche Daumenbewertungen gehören weder in
  /// Quellenmetadaten noch in den Fortschrittsdatensatz.
  void _migrateToVersion20() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (!tableExists('ratings')) _database.execute(_ratingsTable);
      _database.userVersion = 20;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Schema 21: an explicitly chosen online cover may override a folder cover.
  void _migrateToVersion21() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (tableExists('works') &&
          !columnExists('works', 'prefer_generated_cover')) {
        _database.execute(
          'ALTER TABLE works ADD COLUMN prefer_generated_cover INTEGER '
          'NOT NULL DEFAULT 0',
        );
      }
      _database.userVersion = 21;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Schema 22: editable profile notes for people.
  void _migrateToVersion22() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      if (tableExists('people') && !columnExists('people', 'notes')) {
        _database.execute(
          "ALTER TABLE people ADD COLUMN notes TEXT NOT NULL DEFAULT ''",
        );
      }
      _database.userVersion = 22;
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Copies a table into its version 8 shape.
  ///
  /// Legacy databases in the wild — and the migration fixtures — do not
  /// necessarily carry every column, so each target column names the value to
  /// use when the source has nothing to give. Columns that fall back to `id`
  /// do so because they sit under a unique index and a shared literal would
  /// collide.
  void _copyIntoV8Table({
    required String table,
    required String temporary,
    required Map<String, String> columns,
    required String availabilityExpression,
  }) {
    final targets = <String>[];
    final expressions = <String>[];
    for (final entry in columns.entries) {
      targets.add(entry.key);
      expressions.add(columnExists(table, entry.key) ? entry.key : entry.value);
    }
    targets.addAll(['source_id', 'availability']);
    expressions.addAll([
      "'${FundusDatabase.localSourceId}'",
      columnExists(table, 'status') ? availabilityExpression : "'available'",
    ]);
    _database.execute(
      'INSERT INTO $temporary (${targets.join(', ')}) '
      'SELECT ${expressions.join(', ')} FROM $table',
    );
    _database.execute('DROP TABLE $table');
    _database.execute('ALTER TABLE $temporary RENAME TO $table');
  }

  void _rebuildFilesForSources() {
    _database.execute(_filesV8Table);
    _copyIntoV8Table(
      table: 'files',
      temporary: 'files_v8',
      columns: const {
        'id': "''",
        'path': 'id',
        'filename': "''",
        'extension': "''",
        'size': '0',
        'mime_type': 'NULL',
        'content_hash': 'NULL',
        'phash': 'NULL',
        'width': 'NULL',
        'height': 'NULL',
        'duration_ms': 'NULL',
        'video_episode_json': 'NULL',
        'container': 'NULL',
        'audio_codec': 'NULL',
        'codec_profile': 'NULL',
        'audio_channels': 'NULL',
        'sample_rate_hz': 'NULL',
        'file_modified_at': '0',
        'indexed_at': '0',
        'status': "'available'",
      },
      availabilityExpression:
          "CASE status WHEN 'offline' THEN 'offline_copy' "
          "WHEN 'missing' THEN 'unreachable' ELSE 'available' END",
    );
    for (final statement in _filesV8Indexes) {
      _database.execute(statement);
    }
  }

  void _rebuildWorksForSources() {
    _database.execute(_worksV8Table);
    _copyIntoV8Table(
      table: 'works',
      temporary: 'works_v8',
      columns: const {
        'id': "''",
        'kind': "''",
        'source_path': 'id',
        'parent_id': 'NULL',
        'title': "''",
        'sort_title': 'NULL',
        'series_name': 'NULL',
        'series_sequence': 'NULL',
        'year': 'NULL',
        'cover_file_id': 'NULL',
        'generated_cover_path': 'NULL',
        'metadata_json': "'{}'",
        'added_at': '0',
        'status': "'available'",
      },
      availabilityExpression:
          "CASE status WHEN 'missing' THEN 'unreachable' "
          "ELSE 'available' END",
    );
    for (final statement in _worksV8Indexes) {
      _database.execute(statement);
    }
  }
}
