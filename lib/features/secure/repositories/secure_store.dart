import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
// SQLCipher's own factory — never sqflite's global one (see pubspec.yaml).
import 'package:sqflite_sqlcipher/sqflite.dart' as cipher;

import '../services/hidden_bridge.dart';
import '../services/secure_vault_service.dart';

/// Why the secure store could not open.
class SecureStoreException implements Exception {
  const SecureStoreException(this.failure);
  final VaultFailure failure;
  @override
  String toString() => 'SecureStoreException($failure)';
}

/// The secure section's storage: the key vault plus `secure.db`, a separate
/// SQLCipher database opened with the vault's data key.
///
/// **Separate from the main database on purpose.** The main one is opened by
/// Kotlin while the app is dead (cold-start SMS receiver, scheduled worker,
/// notification reply) with no key available; nothing secret may ever be
/// written there. This one only exists, open, between an unlock and the next
/// lock.
class SecureStore {
  SecureStore({
    SecureVaultService vault = const SecureVaultService(),
    HiddenBridge hidden = const HiddenBridge(),
  }) : _vault = vault,
       _hidden = hidden;

  /// The one store the app uses. Shared on purpose: `SecureSessionBloc` holds
  /// its open database and every secure repository reads it — two instances
  /// would each think the other's database was closed.
  static final SecureStore instance = SecureStore();

  final SecureVaultService _vault;
  final HiddenBridge _hidden;
  cipher.Database? _db;

  static const String fileName = 'secure.db';

  /// Version 1 is the schema build 203 shipped with — the first build that
  /// left development (the mentor's test phone). From here on a change raises
  /// this and is carried by [_onUpgrade], never by a reinstall: a test phone's
  /// secure section holds its key and its conversations.
  ///
  /// 2 — `sm_messages.sim`: the SIM an outgoing message left on.
  /// 3 — confirmed deletion and its durable SMS outbox.
  static const int _schemaVersion = 3;

  /// The open database, or null while locked.
  cipher.Database? get database => _db;

  bool get isOpen => _db != null;

  Future<bool> exists() => _vault.exists();

  /// Creates the vault and a fresh database, and leaves it open.
  Future<void> create(String pin) async {
    final keyHex = await _guard(() => _vault.create(pin));
    // A database left behind by an earlier vault can never be opened with
    // this key — and must not be mistaken for this one.
    await _deleteDatabaseFile();
    _db = await _open(keyHex);
  }

  /// Opens the vault with [pin] and the database with its key.
  Future<void> unlock(String pin) =>
      _openWith(() => _guard(() => _vault.unlock(pin)));

  /// Whether [pin] opens the vault; nothing is opened. Throws
  /// [SecureStoreException] (`wrongPin` for a wrong one).
  Future<void> verifyPin(String pin) async {
    await _guard(() => _vault.unlock(pin));
  }

  /// Opens the vault with a strong biometric instead of the PIN.
  Future<void> unlockWithBiometric() =>
      _openWith(() => _guard(_vault.unlockWithBiometric));

  Future<BiometricAvailability> biometricStatus() => _vault.biometricStatus();

  Future<bool> biometricEnabled() => _vault.biometricEnabled();

  /// Turns biometric opening on; [pin] is the section PIN.
  Future<void> enableBiometric(String pin) =>
      _guard(() => _vault.enableBiometric(pin));

  Future<void> disableBiometric() => _guard(_vault.disableBiometric);

  Future<void> _openWith(Future<String> Function() key) async {
    final keyHex = await key();
    try {
      _db = await _open(keyHex);
    } on cipher.DatabaseException catch (e) {
      // The vault opened, so this key is right for the vault; a database it
      // cannot read is corrupt (or belongs to another vault).
      debugPrint('secure.db unreadable: ${e.runtimeType}');
      throw const SecureStoreException(VaultFailure.corrupt);
    }
  }

  Future<void> lock() async {
    final db = _db;
    _db = null;
    await db?.close();
  }

  /// Re-seals the data key under [newPin]. The database is untouched.
  Future<void> rekey(String oldPin, String newPin) =>
      _guard(() => _vault.rekey(oldPin, newPin));

  /// Deletes the vault and the database. What they held is gone for good —
  /// and so is Kotlin's half of the hidden phonebook: with no phonebook,
  /// no number may stay hidden, and nothing sealed can be opened any more.
  Future<void> reset() async {
    await lock();
    await _deleteDatabaseFile();
    await _guard(_vault.destroy);
    await _hidden.forget();
  }

  Future<void> setSecureWindow(bool secure) => _vault.setSecureWindow(secure);

  Future<cipher.Database> _open(String keyHex) async {
    final path = await _path();
    return cipher.openDatabase(
      path,
      // SQLCipher raw-key syntax: the vault's 256-bit key is used as is,
      // instead of being stretched again by SQLCipher's own KDF.
      password: "x'$keyHex'",
      version: _schemaVersion,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
  }

  /// The schema on a database the tests open themselves (ffi, no SQLCipher).
  @visibleForTesting
  static Future<void> createSchemaForTest(cipher.Database db, {int? version}) =>
      _onCreate(db, version ?? _schemaVersion);

  /// Brings a database of [from] up to the current schema, for the tests.
  @visibleForTesting
  static Future<void> upgradeSchemaForTest(cipher.Database db, int from) =>
      _onUpgrade(db, from, _schemaVersion);

  /// One step per version, in order; each leaves every row it found in place.
  static Future<void> _onUpgrade(
    cipher.Database db,
    int oldVersion,
    int newVersion,
  ) async {
    if (oldVersion < 2) {
      await db.execute('ALTER TABLE sm_messages ADD COLUMN sim INTEGER');
    }
    if (oldVersion < 3) await _createDeletionState(db);
  }

  static Future<void> _onCreate(cipher.Database db, int version) async {
    await db.execute('''
      CREATE TABLE secure_meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    await db.insert('secure_meta', {
      'key': 'created_at',
      'value': DateTime.now().millisecondsSinceEpoch.toString(),
    });
    await _createKeyBank(db);
    await _createConversations(db);
    await _createGroups(db);
    if (version >= 3) await _createDeletionState(db);
    await _createHiddenPhonebook(db);
    await _createIntruderPhotos(db);
  }

  static Future<void> _createDeletionState(cipher.DatabaseExecutor db) async {
    await db.execute(
      'ALTER TABLE sm_messages ADD COLUMN delete_pending INTEGER NOT NULL DEFAULT 0',
    );
    await db.execute(
      'ALTER TABLE sg_deliveries ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0',
    );
    await db.execute('''
      CREATE TABLE sm_delete_controls (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        phone TEXT NOT NULL,
        sid INTEGER NOT NULL,
        counter INTEGER NOT NULL,
        kind TEXT NOT NULL,
        is_group INTEGER NOT NULL DEFAULT 0,
        attempted_at INTEGER,
        UNIQUE (phone, sid, counter, kind)
      )
    ''');
  }

  /// «بانک کلید» — see `KeyBankRepository`, the only code that reads or
  /// writes this table.
  ///
  /// This phone's own keys and nothing else: one per authority, the private
  /// key a key file carries and the member certificate (`MemberCert`)
  /// naming it. `key_id` is the certificate's key id
  /// (`MemberCert.keyIdOf`), `phone` the number it names (canonical) and
  /// `generation` its generation; ids are lowercase hex.
  static Future<void> _createKeyBank(cipher.DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE kb_own_keys (
        authority_id TEXT PRIMARY KEY,
        key_id TEXT NOT NULL UNIQUE,
        phone TEXT NOT NULL,
        generation INTEGER NOT NULL,
        secret BLOB NOT NULL,
        cert BLOB NOT NULL,
        imported_at INTEGER NOT NULL
      )
    ''');
  }

  /// Encrypted conversations — see `SecureMessageStore`, the only code that
  /// reads or writes these tables.
  static Future<void> _createConversations(cipher.DatabaseExecutor db) async {
    // One conversation per peer number (canonical). With all four key
    // columns null it is a hidden contact reached by plain SMS.
    // `peer_public` is the peer's member certificate once they have
    // answered; `peer_key_id` is empty until then — who holds a number is
    // only known from their certificate. `own_key_id`: the key of ours that
    // talks to them. `peer_generation`: the highest certificate generation
    // seen for the peer — an older one is refused. `listed`: a group makes a
    // one-to-one conversation with every member, kept out of the list until
    // something is said in it.
    await db.execute('''
      CREATE TABLE sm_conversations (
        phone TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        peer_key_id TEXT,
        peer_public BLOB,
        own_key_id TEXT,
        created_at INTEGER NOT NULL,
        last_at INTEGER NOT NULL,
        unread INTEGER NOT NULL DEFAULT 0,
        seen_sid INTEGER,
        seen_counter INTEGER,
        listed INTEGER NOT NULL DEFAULT 1,
        peer_generation INTEGER
      )
    ''');
    // Ratchet states and our pending handshakes. Stored BEFORE the SMS that
    // used them goes out, so a crash can never reuse a message key.
    // `kind`: see `SessionKind`. `offered_at`: when our post-quantum upgrade
    // offer went out on it. `send_failed`: the radio reported that the
    // control SMS this session sent last — our session request on a pending
    // one, our upgrade offer on an established one — did not go out.
    await db.execute('''
      CREATE TABLE sm_sessions (
        phone TEXT NOT NULL,
        sid INTEGER NOT NULL,
        pending INTEGER NOT NULL,
        state BLOB NOT NULL,
        created_at INTEGER NOT NULL,
        kind TEXT NOT NULL,
        offered_at INTEGER,
        send_failed INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (phone, sid)
      )
    ''');
    // Every session request we answered, by the SHA-256 of its text: one
    // seen before is never answered again (`SecureMessageStore.answered`).
    await db.execute('''
      CREATE TABLE sm_answered_requests (
        digest TEXT PRIMARY KEY,
        answered_at INTEGER NOT NULL
      )
    ''');
    // `sid`/`counter`: the session and counter the message travelled with —
    // what a «دیده شد» or «حذف برای هر دو» names it by. `plain`: an
    // unencrypted SMS with a hidden contact. `ttl`: a timed message's
    // lifetime in seconds — an outgoing copy goes `ttl` after it was sent,
    // an incoming one `ttl` after it was first shown (`seen_at`); see
    // `SecureMessageStore.purgeExpired`. `sim`: the subscription id an
    // outgoing message was handed to the radio on, for «ارسال با سیم ۱»
    // under its bubble; null before it went out and on incoming ones.
    // (Added in version 2 — keep [_onUpgrade] in step.)
    await db.execute('''
      CREATE TABLE sm_messages (
        id TEXT PRIMARY KEY,
        phone TEXT NOT NULL,
        outgoing INTEGER NOT NULL,
        body TEXT NOT NULL,
        timestamp INTEGER NOT NULL,
        status TEXT NOT NULL,
        sid INTEGER,
        counter INTEGER,
        delete_after_seen INTEGER NOT NULL DEFAULT 0,
        seen_at INTEGER,
        parts INTEGER,
        plain INTEGER NOT NULL DEFAULT 0,
        ttl INTEGER,
        sim INTEGER
      )
    ''');
    await db.execute(
      'CREATE INDEX sm_messages_thread ON sm_messages (phone, timestamp)',
    );
    await db.execute(
      'CREATE UNIQUE INDEX sm_messages_wire ON sm_messages '
      '(phone, outgoing, sid, counter) WHERE sid IS NOT NULL',
    );
    // Packets taken from the main database's `secure_queue` that cannot be
    // processed yet (a message that arrived before its session's handshake).
    await db.execute('''
      CREATE TABLE sm_inbox (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        address TEXT NOT NULL,
        body TEXT NOT NULL,
        timestamp INTEGER NOT NULL,
        received_at INTEGER NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        UNIQUE (address, body)
      )
    ''');
  }

  /// Encrypted groups — see `SecureGroupStore`, the only code that reads or
  /// writes these tables.
  ///
  /// SMS has no multicast: a group message is one row here and one delivery
  /// per member, each sealed over that member's own session.
  static Future<void> _createGroups(cipher.DatabaseExecutor db) async {
    // `creator` null = this phone. `pending_info`: a message arrived before
    // the group's definition; the first definition then decides the creator.
    // `left`: the creator's newest definition no longer lists this phone.
    await db.execute('''
      CREATE TABLE sg_groups (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        mode INTEGER NOT NULL,
        version INTEGER NOT NULL,
        creator TEXT,
        pending_info INTEGER NOT NULL DEFAULT 0,
        left_group INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        last_at INTEGER NOT NULL,
        unread INTEGER NOT NULL DEFAULT 0
      )
    ''');
    // Every member but the creator (a receiver adds the creator itself).
    // Creator side: `info_version` is the definition this member was last
    // sent; `removed` keeps a dropped member until they are told.
    await db.execute('''
      CREATE TABLE sg_members (
        group_id TEXT NOT NULL,
        phone TEXT NOT NULL,
        key_id TEXT NOT NULL,
        position INTEGER NOT NULL,
        info_version INTEGER NOT NULL DEFAULT 0,
        removed INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (group_id, phone)
      )
    ''');
    // `sender` null = ours. Incoming: `sid`/`counter` of the pairwise
    // session it came on (what a receipt or a delete names). `ttl` as in
    // `sm_messages`.
    await db.execute('''
      CREATE TABLE sg_messages (
        id TEXT PRIMARY KEY,
        group_id TEXT NOT NULL,
        sender TEXT,
        body TEXT NOT NULL,
        timestamp INTEGER NOT NULL,
        status TEXT NOT NULL,
        sid INTEGER,
        counter INTEGER,
        delete_after_seen INTEGER NOT NULL DEFAULT 0,
        seen_at INTEGER,
        ttl INTEGER
      )
    ''');
    await db.execute(
      'CREATE INDEX sg_messages_thread ON sg_messages (group_id, timestamp)',
    );
    // One per member an outgoing group message goes to.
    await db.execute('''
      CREATE TABLE sg_deliveries (
        message_id TEXT NOT NULL,
        phone TEXT NOT NULL,
        status TEXT NOT NULL,
        sid INTEGER,
        counter INTEGER,
        parts INTEGER,
        PRIMARY KEY (message_id, phone)
      )
    ''');
    await db.execute(
      'CREATE INDEX sg_deliveries_phone ON sg_deliveries (phone, status)',
    );
  }

  /// «دفترچه مخفی» — see `HiddenContactsRepository`, the only code that
  /// reads or writes these tables. Numbers are canonical, like everything
  /// else in this database.
  static Future<void> _createHiddenPhonebook(cipher.DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE hc_contacts (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        note TEXT,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE hc_numbers (
        contact_id TEXT NOT NULL,
        phone TEXT NOT NULL,
        label TEXT,
        position INTEGER NOT NULL,
        PRIMARY KEY (contact_id, phone)
      )
    ''');
    await db.execute('CREATE INDEX hc_numbers_phone ON hc_numbers (phone)');
    // Calls with hidden numbers, moved out of the system call log. `call_type`
    // is the raw `CallLog.Calls.TYPE` — mapped in Dart like the mirror's.
    // UNIQUE: a row swept twice (sealed, then the delete failed) is one call.
    await db.execute('''
      CREATE TABLE hc_calls (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        phone TEXT NOT NULL,
        call_type INTEGER NOT NULL,
        timestamp INTEGER NOT NULL,
        duration INTEGER,
        account TEXT,
        UNIQUE (phone, timestamp, call_type)
      )
    ''');
    await db.execute('CREATE INDEX hc_calls_time ON hc_calls (timestamp DESC)');
  }

  /// The photos taken after wrong PIN entries (matrix row 32), opened from
  /// what Kotlin sealed to the section's key while it was locked — see
  /// `IntruderRepository`.
  static Future<void> _createIntruderPhotos(cipher.DatabaseExecutor db) =>
      db.execute('''
        CREATE TABLE ip_photos (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          taken_at INTEGER NOT NULL,
          camera TEXT NOT NULL,
          failed_attempts INTEGER NOT NULL,
          jpeg BLOB,
          seen INTEGER NOT NULL DEFAULT 0,
          UNIQUE (taken_at, camera)
        )
      ''');

  Future<String> _path() async =>
      p.join(await cipher.getDatabasesPath(), fileName);

  Future<void> _deleteDatabaseFile() async {
    final path = await _path();
    for (final suffix in const ['', '-journal', '-wal', '-shm']) {
      final file = File('$path$suffix');
      if (await file.exists()) await file.delete();
    }
  }

  static Future<T> _guard<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on VaultException catch (e) {
      throw SecureStoreException(e.failure);
    }
  }
}
