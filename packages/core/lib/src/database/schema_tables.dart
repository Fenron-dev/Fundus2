part of 'fundus_database.dart';

const _ratingsTable = '''
CREATE TABLE ratings (
  id TEXT PRIMARY KEY,
  work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
  file_id TEXT REFERENCES files(id) ON DELETE SET NULL,
  user_id TEXT NOT NULL DEFAULT 'default',
  value INTEGER NOT NULL CHECK (value IN (-1, 1)),
  updated_at INTEGER NOT NULL,
  UNIQUE (work_id, file_id, user_id)
)
''';

const _personRolesTable = '''
CREATE TABLE person_roles (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  aliases_json TEXT NOT NULL DEFAULT '[]',
  position INTEGER NOT NULL DEFAULT 0
)
''';

/// Womit eine frische Bibliothek anfängt.
///
/// Die Aliase sind das, was die Anbieter schicken; kleingeschrieben verglichen
/// und als Teilzeichenkette, weil TMDB `Directing · Director` sagt, wo AniList
/// `Director` sagt. Ergänzen kann man sie in den Einstellungen — das ist der
/// Unterschied zu einer Kette von Vergleichen im Code.
const _builtInRoles = <({String name, List<String> aliases})>[
  (name: 'Darsteller', aliases: ['darsteller', 'actor', 'actress', 'cast']),
  (name: 'Regie', aliases: ['director', 'regie', 'directing']),
  (name: 'Drehbuch', aliases: ['writer', 'writing', 'drehbuch', 'screenplay']),
  (name: 'Produktion', aliases: ['producer', 'production', 'produktion']),
  (name: 'Kamera & Bild', aliases: ['camera', 'cinematograph', 'kamera']),
  (name: 'Musik', aliases: ['music', 'composer', 'musik', 'soundtrack']),
  (
    name: 'Autor',
    aliases: ['author', 'autor', 'urheber', 'story', 'original creator'],
  ),
  (name: 'Zeichnung', aliases: ['art', 'artist', 'zeichnung', 'illustrator']),
  (name: 'Übersetzung', aliases: ['translator', 'übersetzung', 'translation']),
  (name: 'Sprecher', aliases: ['narrator', 'sprecher', 'voice', 'seiyuu']),
  (name: 'Verlag', aliases: ['publisher', 'verlag', 'studio', 'label']),
];

const _version1Statements = <String>[
  '''
  CREATE TABLE files (
    id TEXT PRIMARY KEY,
    path TEXT NOT NULL UNIQUE,
    filename TEXT NOT NULL,
    extension TEXT NOT NULL DEFAULT '',
    size INTEGER NOT NULL CHECK (size >= 0),
    mime_type TEXT,
    content_hash TEXT,
    phash TEXT,
    width INTEGER,
    height INTEGER,
    duration_ms INTEGER,
    video_episode_json TEXT,
    file_modified_at INTEGER NOT NULL,
    indexed_at INTEGER NOT NULL,
    status TEXT NOT NULL DEFAULT 'available'
      CHECK (status IN ('available', 'missing', 'offline', 'ignored'))
  )
  ''',
  'CREATE INDEX files_content_hash_idx ON files(content_hash)',
  'CREATE INDEX files_status_idx ON files(status)',
  '''
  CREATE TABLE works (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    source_path TEXT NOT NULL UNIQUE,
    parent_id TEXT REFERENCES works(id) ON DELETE SET NULL,
    title TEXT NOT NULL,
    sort_title TEXT,
    series_name TEXT,
    series_sequence REAL,
    year INTEGER,
    cover_file_id TEXT REFERENCES files(id) ON DELETE SET NULL,
    prefer_generated_cover INTEGER NOT NULL DEFAULT 0,
    metadata_json TEXT NOT NULL DEFAULT '{}',
    added_at INTEGER NOT NULL,
    status TEXT NOT NULL DEFAULT 'available'
  )
  ''',
  'CREATE INDEX works_parent_idx ON works(parent_id)',
  'CREATE INDEX works_kind_idx ON works(kind)',
  '''
  CREATE TABLE work_files (
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    file_id TEXT NOT NULL REFERENCES files(id) ON DELETE CASCADE,
    position INTEGER NOT NULL DEFAULT 0,
    role TEXT NOT NULL DEFAULT 'content'
      CHECK (role IN ('content', 'cover', 'subtitle', 'sidecar', 'attachment', 'variant')),
    target_profile TEXT,
    PRIMARY KEY (work_id, file_id, role)
  )
  ''',
  'CREATE INDEX work_files_order_idx ON work_files(work_id, role, position)',
  '''
  CREATE TABLE people (
    id TEXT PRIMARY KEY,
    display_name TEXT NOT NULL,
    sort_name TEXT,
    aliases_json TEXT NOT NULL DEFAULT '[]',
    external_ids_json TEXT NOT NULL DEFAULT '{}',
    notes TEXT NOT NULL DEFAULT '',
    image_path TEXT
  )
  ''',
  '''
  CREATE TABLE work_people (
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    person_id TEXT NOT NULL REFERENCES people(id) ON DELETE CASCADE,
    role TEXT NOT NULL,
    position INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (work_id, person_id, role)
  )
  ''',
  '''
  CREATE TABLE progress (
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    user_id TEXT NOT NULL DEFAULT 'default',
    file_id TEXT REFERENCES files(id) ON DELETE SET NULL,
    position_kind TEXT NOT NULL,
    position_schema_version INTEGER NOT NULL DEFAULT 1,
    numeric_value REAL,
    position_key TEXT,
    position_label TEXT,
    chapter_id TEXT,
    element_id TEXT,
    scroll_offset REAL,
    total REAL,
    finished INTEGER NOT NULL DEFAULT 0 CHECK (finished IN (0, 1)),
    revision INTEGER NOT NULL DEFAULT 1,
    updated_at INTEGER NOT NULL,
    device_id TEXT NOT NULL,
    operation_id TEXT NOT NULL UNIQUE,
    PRIMARY KEY (work_id, user_id)
  )
  ''',
  '''
  CREATE TABLE progress_revisions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    user_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    snapshot_json TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    UNIQUE (work_id, user_id, revision)
  )
  ''',
  '''
  CREATE TABLE play_events (
    id TEXT PRIMARY KEY,
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    started_at INTEGER NOT NULL,
    ended_at INTEGER,
    seconds_played INTEGER NOT NULL DEFAULT 0,
    device_id TEXT NOT NULL,
    user_id TEXT NOT NULL DEFAULT 'default'
  )
  ''',
  '''
  CREATE TABLE notes (
    id TEXT PRIMARY KEY,
    work_id TEXT REFERENCES works(id) ON DELETE CASCADE,
    file_id TEXT REFERENCES files(id) ON DELETE CASCADE,
    user_id TEXT NOT NULL DEFAULT 'default',
    markdown TEXT NOT NULL DEFAULT '',
    revision INTEGER NOT NULL DEFAULT 1,
    updated_at INTEGER NOT NULL,
    CHECK (work_id IS NOT NULL OR file_id IS NOT NULL)
  )
  ''',
  '''
  CREATE TABLE bookmarks (
    id TEXT PRIMARY KEY,
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    file_id TEXT REFERENCES files(id) ON DELETE SET NULL,
    user_id TEXT NOT NULL DEFAULT 'default',
    position_kind TEXT NOT NULL,
    numeric_value REAL,
    position_key TEXT,
    position_label TEXT,
    label TEXT,
    note TEXT,
    color TEXT,
    quote TEXT,
    created_at INTEGER NOT NULL
  )
  ''',
  'CREATE TABLE tags (id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, '
      'color TEXT, protected INTEGER NOT NULL DEFAULT 0)',
  '''
  CREATE TABLE work_tags (
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    tag_id TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    PRIMARY KEY (work_id, tag_id)
  )
  ''',
  '''
  CREATE TABLE collections (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    parent_id TEXT REFERENCES collections(id) ON DELETE SET NULL,
    kind TEXT NOT NULL DEFAULT 'manual',
    rules_json TEXT,
    created_at INTEGER NOT NULL
  )
  ''',
  '''
  CREATE TABLE collection_works (
    collection_id TEXT NOT NULL REFERENCES collections(id) ON DELETE CASCADE,
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    position INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (collection_id, work_id)
  )
  ''',
  '''
  CREATE TABLE playlists (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('manual', 'smart', 'series')),
    media_type TEXT,
    filter_json TEXT,
    sort_json TEXT NOT NULL DEFAULT '[]',
    revision INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  )
  ''',
  '''
  CREATE TABLE playlist_items (
    id TEXT PRIMARY KEY,
    playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    file_id TEXT,
    position INTEGER NOT NULL,
    UNIQUE (playlist_id, position)
  )
  ''',
  '''
  CREATE TABLE playback_sessions (
    id TEXT PRIMARY KEY,
    playlist_id TEXT REFERENCES playlists(id) ON DELETE SET NULL,
    playlist_revision INTEGER,
    current_index INTEGER NOT NULL DEFAULT 0,
    current_position_json TEXT NOT NULL,
    shuffle_order_json TEXT NOT NULL DEFAULT '[]',
    repeat_mode TEXT NOT NULL DEFAULT 'none',
    user_id TEXT NOT NULL DEFAULT 'default',
    device_id TEXT NOT NULL,
    updated_at INTEGER NOT NULL
  )
  ''',
  '''
  CREATE TABLE playback_session_items (
    session_id TEXT NOT NULL REFERENCES playback_sessions(id) ON DELETE CASCADE,
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    file_ids_json TEXT NOT NULL DEFAULT '[]',
    position INTEGER NOT NULL,
    PRIMARY KEY (session_id, position)
  )
  ''',
  '''
  CREATE TABLE property_definitions (
    id TEXT PRIMARY KEY,
    media_kind TEXT NOT NULL,
    name TEXT NOT NULL,
    value_type TEXT NOT NULL,
    options_json TEXT,
    protected INTEGER NOT NULL DEFAULT 0,
    position INTEGER NOT NULL DEFAULT 0,
    UNIQUE (media_kind, name)
  )
  ''',
  '''
  CREATE TABLE work_properties (
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    definition_id TEXT NOT NULL REFERENCES property_definitions(id) ON DELETE CASCADE,
    value_json TEXT NOT NULL,
    source TEXT NOT NULL DEFAULT 'user',
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (work_id, definition_id)
  )
  ''',
  '''
  CREATE VIRTUAL TABLE search_index USING fts5(
    entity_type UNINDEXED,
    entity_id UNINDEXED,
    title,
    body,
    tags,
    tokenize = 'unicode61 remove_diacritics 2'
  )
  ''',
];

const _filesV8Table = '''
CREATE TABLE files_v8 (
  id TEXT PRIMARY KEY,
  source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
  path TEXT NOT NULL,
  filename TEXT NOT NULL,
  extension TEXT NOT NULL DEFAULT '',
  size INTEGER NOT NULL CHECK (size >= 0),
  mime_type TEXT,
  content_hash TEXT,
  phash TEXT,
  width INTEGER,
  height INTEGER,
  duration_ms INTEGER,
  video_episode_json TEXT,
  container TEXT,
  audio_codec TEXT,
  codec_profile TEXT,
  audio_channels INTEGER,
  sample_rate_hz INTEGER,
  availability TEXT NOT NULL DEFAULT 'available'
    CHECK (availability IN ('available', 'offline_copy', 'remote',
                            'unreachable', 'in_archive')),
  offline_path TEXT,
  file_modified_at INTEGER NOT NULL,
  indexed_at INTEGER NOT NULL,
  status TEXT NOT NULL DEFAULT 'available'
    CHECK (status IN ('available', 'missing', 'offline', 'ignored'))
)
''';

const _filesV8Indexes = <String>[
  'CREATE UNIQUE INDEX files_source_path_idx ON files(source_id, path)',
  'CREATE INDEX files_content_hash_idx ON files(content_hash)',
  'CREATE INDEX files_status_idx ON files(status)',
  'CREATE INDEX files_availability_idx ON files(availability)',
];

const _worksV8Table = '''
CREATE TABLE works_v8 (
  id TEXT PRIMARY KEY,
  source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
  kind TEXT NOT NULL,
  source_path TEXT NOT NULL,
  -- Named for the table this becomes after the rename: with
  -- legacy_alter_table the reference text is kept verbatim.
  parent_id TEXT REFERENCES works(id) ON DELETE SET NULL,
  title TEXT NOT NULL,
  sort_title TEXT,
  series_name TEXT,
  series_sequence REAL,
  year INTEGER,
  cover_file_id TEXT REFERENCES files(id) ON DELETE SET NULL,
  generated_cover_path TEXT,
  prefer_generated_cover INTEGER NOT NULL DEFAULT 0,
  backdrop_path TEXT,
  metadata_json TEXT NOT NULL DEFAULT '{}',
  availability TEXT NOT NULL DEFAULT 'available'
    CHECK (availability IN ('available', 'offline_copy', 'remote',
                            'unreachable', 'in_archive')),
  added_at INTEGER NOT NULL,
  status TEXT NOT NULL DEFAULT 'available'
)
''';

const _worksV8Indexes = <String>[
  'CREATE UNIQUE INDEX works_source_path_idx ON works(source_id, source_path)',
  'CREATE INDEX works_parent_idx ON works(parent_id)',
  'CREATE INDEX works_kind_idx ON works(kind)',
  'CREATE INDEX works_availability_idx ON works(availability)',
];

const _version8Statements = <String>[
  '''
  CREATE TABLE IF NOT EXISTS sources (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('vault', 'peer')),
    display_name TEXT NOT NULL,
    library_id TEXT NOT NULL DEFAULT '',
    vault_path TEXT,
    base_url TEXT,
    cert_pin TEXT,
    sync_cursor INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL DEFAULT 'unknown'
      CHECK (status IN ('available', 'unreachable', 'unknown')),
    last_seen_at INTEGER
  )
  ''',
  "INSERT OR IGNORE INTO sources (id, kind, display_name, status) "
      "VALUES ('${FundusDatabase.localSourceId}', 'vault', "
      "'Diese Bibliothek', 'available')",
];

const _version9Statements = <String>[
  '''
  CREATE TABLE IF NOT EXISTS progress_choices (
    work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    user_id TEXT NOT NULL DEFAULT 'default',
    position_json TEXT NOT NULL,
    file_id TEXT,
    finished INTEGER NOT NULL DEFAULT 0 CHECK (finished IN (0, 1)),
    device_id TEXT NOT NULL,
    device_name TEXT NOT NULL DEFAULT '',
    updated_at INTEGER NOT NULL,
    recorded_at INTEGER NOT NULL,
    PRIMARY KEY (work_id, user_id)
  )
  ''',
];

const _version11Statements = <String>[
  '''
  CREATE TABLE IF NOT EXISTS watched_files (
    work_id TEXT NOT NULL,
    file_id TEXT NOT NULL,
    user_id TEXT NOT NULL DEFAULT 'default',
    finished INTEGER NOT NULL DEFAULT 1 CHECK (finished IN (0, 1)),
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (work_id, file_id, user_id)
  )
  ''',
  'CREATE INDEX IF NOT EXISTS watched_files_work_idx '
      'ON watched_files(work_id, user_id)',
];

const _version12Statements = <String>[
  '''
  CREATE TABLE IF NOT EXISTS file_details (
    work_id TEXT NOT NULL,
    file_id TEXT NOT NULL,
    title TEXT,
    description TEXT,
    published_at INTEGER,
    PRIMARY KEY (work_id, file_id)
  )
  ''',
];

const _version15Statements = <String>[
  '''
  CREATE TABLE IF NOT EXISTS file_progress (
    work_id TEXT NOT NULL,
    file_id TEXT NOT NULL,
    user_id TEXT NOT NULL DEFAULT 'default',
    position REAL NOT NULL,
    total REAL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (work_id, file_id, user_id)
  )
  ''',
];

const _version13Statements = <String>[
  '''
  CREATE TABLE IF NOT EXISTS favourites (
    work_id TEXT NOT NULL,
    user_id TEXT NOT NULL DEFAULT 'default',
    added_at INTEGER NOT NULL,
    PRIMARY KEY (work_id, user_id)
  )
  ''',
];

const _peopleTable = '''
CREATE TABLE people (
  id TEXT PRIMARY KEY,
  display_name TEXT NOT NULL,
  sort_name TEXT,
  aliases_json TEXT NOT NULL DEFAULT '[]',
  external_ids_json TEXT NOT NULL DEFAULT '{}',
  notes TEXT NOT NULL DEFAULT '',
  image_path TEXT
)
''';

const _workPeopleTable = '''
CREATE TABLE work_people (
  work_id TEXT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
  person_id TEXT NOT NULL REFERENCES people(id) ON DELETE CASCADE,
  role TEXT NOT NULL,
  position INTEGER NOT NULL DEFAULT 0,
  source TEXT NOT NULL DEFAULT 'provider',
  PRIMARY KEY (work_id, person_id, role)
)
''';
