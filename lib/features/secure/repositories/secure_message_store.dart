import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
// SQLCipher's API types — encrypted conversations live only in `secure.db`.
import 'package:sqflite_sqlcipher/sqflite.dart' as cipher;

import 'key_bank_repository.dart' show KeyBankLockedException;
import 'secure_store.dart';

/// Where an outgoing encrypted message is. Stored by name.
enum SecureMessageStatus {
  /// Waiting for a session (the handshake is still under way).
  queued,

  /// Encrypted and handed to the radio.
  sending,
  sent,
  delivered,

  /// The peer's «دیده شد» covered it.
  seen,
  failed,

  /// An incoming message.
  received,
}

class SecureConversation extends Equatable {
  const SecureConversation({
    required this.phone,
    required this.name,
    this.peerKeyId,
    this.peerPublic,
    this.ownKeyId,
    required this.createdAt,
    required this.lastAt,
    this.unread = 0,
    this.lastBody,
    this.lastOutgoing = false,
    this.seenSid,
    this.seenCounter,
    this.peerGeneration,
    this.upgraded = false,
  });

  /// The conversation has a post-quantum session (`Upgrade`); until then it
  /// runs on the X25519 session of the handshake.
  final bool upgraded;

  /// What the conversation header may claim: «رمزشده پساکوانتومی».
  bool get quantumSafe => upgraded;

  /// The highest certificate generation seen for the peer; an older
  /// certificate is refused (the issuance panel raised it for a lost phone).
  final int? peerGeneration;

  /// The peer's number, canonical — the conversation's key.
  final String phone;
  final String name;

  /// Null for a conversation without a key: a hidden contact reached by
  /// plain SMS (phase G). Otherwise [peerPublic] is the peer's member
  /// certificate once they have answered, and [peerKeyId] is empty until
  /// then — who holds a number is only known from their certificate.
  final String? peerKeyId;
  final Uint8List? peerPublic;

  /// Which of our identities talks to this peer; null without a key.
  final String? ownKeyId;

  /// Whether messages here are encrypted (else plain SMS).
  bool get encrypted =>
      peerKeyId != null && peerPublic != null && ownKeyId != null;
  final int createdAt;
  final int lastAt;
  final int unread;

  /// The newest message, for the inbox row (not stored in this table).
  final String? lastBody;
  final bool lastOutgoing;

  /// The last «دیده شد» we sent: session and counter it covered.
  final int? seenSid;
  final int? seenCounter;

  /// The same conversation under the name the screens show (see
  /// `SecureMessagesBloc._displayNames`); nothing is stored.
  SecureConversation named(String display) => display == name
      ? this
      : SecureConversation(
          phone: phone,
          name: display,
          peerKeyId: peerKeyId,
          peerPublic: peerPublic,
          ownKeyId: ownKeyId,
          createdAt: createdAt,
          lastAt: lastAt,
          unread: unread,
          lastBody: lastBody,
          lastOutgoing: lastOutgoing,
          seenSid: seenSid,
          seenCounter: seenCounter,
          peerGeneration: peerGeneration,
          upgraded: upgraded,
        );

  @override
  List<Object?> get props => [
    phone,
    name,
    peerKeyId,
    ownKeyId,
    lastAt,
    unread,
    lastBody,
    lastOutgoing,
    seenSid,
    seenCounter,
    peerGeneration,
    upgraded,
  ];
}

class SecureMessage extends Equatable {
  const SecureMessage({
    required this.id,
    required this.phone,
    required this.outgoing,
    required this.body,
    required this.timestamp,
    required this.status,
    this.sid,
    this.counter,
    this.deleteAfterSeen = false,
    this.deletePending = false,
    this.seenAt,
    this.parts,
    this.plain = false,
    this.ttl,
    this.sim,
  });

  final String id;
  final String phone;
  final bool outgoing;
  final String body;
  final int timestamp;
  final SecureMessageStatus status;

  /// Outgoing: the subscription id it was handed to the radio on — what
  /// «ارسال با سیم ۱» under the bubble names. Null until it went out.
  final int? sim;

  /// The session and counter it travelled with; null while still queued.
  final int? sid;
  final int? counter;
  final bool deleteAfterSeen;
  final bool deletePending;

  /// Incoming: when it was first on screen here.
  final int? seenAt;
  final int? parts;

  /// A plain (unencrypted) SMS with a hidden contact.
  final bool plain;

  /// A timed message (matrix row 16): its lifetime in seconds.
  final int? ttl;

  /// When it goes: ours [ttl] after sending, theirs [ttl] after it was
  /// first shown (null until then).
  int? get expiresAt {
    final t = ttl;
    if (t == null) return null;
    final from = outgoing ? timestamp : seenAt;
    return from == null ? null : from + t * 1000;
  }

  static SecureMessage fromRow(Map<String, Object?> r) => SecureMessage(
    id: r['id'] as String,
    phone: r['phone'] as String,
    outgoing: r['outgoing'] == 1,
    body: r['body'] as String,
    timestamp: r['timestamp'] as int,
    status:
        SecureMessageStatus.values.asNameMap()[r['status']] ??
        SecureMessageStatus.failed,
    sid: r['sid'] as int?,
    counter: r['counter'] as int?,
    deleteAfterSeen: r['delete_after_seen'] == 1,
    deletePending: r['delete_pending'] == 1,
    seenAt: r['seen_at'] as int?,
    parts: r['parts'] as int?,
    plain: r['plain'] == 1,
    ttl: r['ttl'] as int?,
    sim: r['sim'] as int?,
  );

  @override
  List<Object?> get props => [
    id,
    phone,
    outgoing,
    body,
    timestamp,
    status,
    sid,
    counter,
    deleteAfterSeen,
    deletePending,
    seenAt,
    parts,
    plain,
    ttl,
    sim,
  ];
}

enum DeleteControlKind { deleteRequest, deleted, tombstone }

typedef StoredDeleteControl = ({
  int id,
  String phone,
  int sid,
  int counter,
  DeleteControlKind kind,
  bool group,
});

/// A stored ratchet state or pending handshake.
class StoredSession {
  const StoredSession({
    required this.phone,
    required this.sid,
    required this.pending,
    required this.state,
    required this.createdAt,
    required this.kind,
    this.offeredAt,
    this.sendFailed = false,
  });
  final String phone;
  final int sid;

  /// Our INIT, waiting for its RESPONSE.
  final bool pending;
  final Uint8List state;
  final int createdAt;
  final String kind;

  /// [SessionKind.certInitiated]: when our upgrade offer went out.
  final int? offeredAt;

  /// The radio said the control SMS this session sent last did not go out
  /// (see `sm_sessions.send_failed`).
  final bool sendFailed;

  /// Not sent on yet: see [SessionKind.pqStandby].
  bool get sendable => !pending && kind != SessionKind.pqStandby;
}

/// Where an encrypted conversation's secure channel stands — what the
/// conversation screen tells the user, so a channel that is not coming, or
/// an upgrade that stalled, is never silent.
class SecureChannelInfo extends Equatable {
  const SecureChannelInfo({
    this.established = false,
    this.pendingSince,
    this.requestFailed = false,
    this.upgraded = false,
    this.sessionSince,
    this.canOfferUpgrade = false,
    this.upgradeOfferedAt,
    this.upgradeOfferFailed = false,
  });

  /// A session exists: messages go out.
  final bool established;

  /// Our session request is waiting for its answer, since then (ms).
  final int? pendingSince;

  /// The radio said our session request did not go out.
  final bool requestFailed;

  /// A post-quantum session exists.
  final bool upgraded;

  /// When the newest established session was made (ms).
  final int? sessionSince;

  /// We started the handshake, so the upgrade is ours to offer.
  final bool canOfferUpgrade;

  /// When our upgrade offer went out (ms), and whether the radio said it
  /// did not.
  final int? upgradeOfferedAt;
  final bool upgradeOfferFailed;

  @override
  List<Object?> get props => [
    established,
    pendingSince,
    requestFailed,
    upgraded,
    sessionSince,
    canOfferUpgrade,
    upgradeOfferedAt,
    upgradeOfferFailed,
  ];
}

/// `sm_sessions.kind` — how a session was made (secure.db v7).
abstract final class SessionKind {
  /// A handshake (`CertHandshake`) we started — we offer its post-quantum
  /// upgrade.
  static const certInitiated = 'cert-i';

  /// A handshake we answered — the peer offers the upgrade.
  static const certResponded = 'cert-r';

  /// Upgraded (`Upgrade`).
  static const pq = 'pq';

  /// Upgraded by us as the accepter, but not sent on until the offerer is
  /// heard on it: our answer may have been lost, and the offerer would then
  /// not have it.
  static const pqStandby = 'pq-standby';
}

/// A packet taken from the main database's queue, not processed yet.
class InboxPacket {
  const InboxPacket({
    required this.id,
    required this.address,
    required this.body,
    required this.timestamp,
    required this.attempts,
  });
  final int id;
  final String address;
  final String body;
  final int timestamp;
  final int attempts;
}

/// Encrypted conversations, in `secure.db` (tables made by [SecureStore]).
/// Works only while the secure section is open; otherwise every call throws
/// [KeyBankLockedException].
class SecureMessageStore {
  SecureMessageStore({cipher.Database? Function()? database})
    : _database = database ?? (() => SecureStore.instance.database);

  final cipher.Database? Function() _database;

  cipher.Database get db =>
      _database() ?? (throw const KeyBankLockedException());

  // ── Conversations ────────────────────────────────────────────────────────

  Future<List<SecureConversation>> conversations() async {
    final rows = await db.rawQuery('''
      SELECT c.*,
             (SELECT m.body FROM sm_messages m WHERE m.phone = c.phone
               ORDER BY m.timestamp DESC LIMIT 1) AS last_body,
             (SELECT m.outgoing FROM sm_messages m WHERE m.phone = c.phone
               ORDER BY m.timestamp DESC LIMIT 1) AS last_outgoing,
             EXISTS (SELECT 1 FROM sm_sessions s WHERE s.phone = c.phone
               AND s.kind = 'pq') AS upgraded
        FROM sm_conversations c
       WHERE c.listed = 1
          OR EXISTS (SELECT 1 FROM sm_messages m WHERE m.phone = c.phone)
       ORDER BY c.last_at DESC
    ''');
    return rows.map(_conversation).toList();
  }

  /// Number → name of every conversation, listed or not — how a group
  /// names its members.
  Future<Map<String, String>> names() async {
    final rows = await db.query('sm_conversations', columns: ['phone', 'name']);
    return {for (final r in rows) r['phone'] as String: r['name'] as String};
  }

  Future<SecureConversation?> conversation(String phone) async {
    final rows = await db.rawQuery(
      '''
      SELECT c.*,
             EXISTS (SELECT 1 FROM sm_sessions s WHERE s.phone = c.phone
               AND s.kind = 'pq') AS upgraded
        FROM sm_conversations c
       WHERE c.phone = ?
    ''',
      [phone],
    );
    return rows.isEmpty ? null : _conversation(rows.first);
  }

  /// The encrypted conversation with the holder of key [peerKeyId], if any —
  /// how a packet from a member's *other* SIM finds its conversation.
  Future<String?> phoneForPeerKey(String peerKeyId) async {
    final rows = await db.query(
      'sm_conversations',
      columns: ['phone'],
      where: 'peer_key_id = ?',
      whereArgs: [peerKeyId],
      // The one the user sees first; an unlisted one made by a request from
      // another SIM only when there is nothing else.
      orderBy: 'listed DESC, last_at DESC',
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['phone'] as String;
  }

  /// Numbers that hold session [sid] (established, or ours pending when
  /// [pending]) — candidates for a packet that came from an unknown number.
  Future<List<String>> phonesWithSession(
    int sid, {
    bool pending = false,
  }) async {
    final rows = await db.query(
      'sm_sessions',
      columns: ['phone'],
      where: 'sid = ? AND pending = ?',
      whereArgs: [sid, pending ? 1 : 0],
      orderBy: 'created_at DESC',
    );
    return [for (final r in rows) r['phone'] as String];
  }

  SecureConversation _conversation(Map<String, Object?> r) =>
      SecureConversation(
        phone: r['phone'] as String,
        name: r['name'] as String,
        peerKeyId: r['peer_key_id'] as String?,
        peerPublic: r['peer_public'] as Uint8List?,
        ownKeyId: r['own_key_id'] as String?,
        createdAt: r['created_at'] as int,
        lastAt: r['last_at'] as int,
        unread: r['unread'] as int,
        lastBody: r['last_body'] as String?,
        lastOutgoing: r['last_outgoing'] == 1,
        seenSid: r['seen_sid'] as int?,
        seenCounter: r['seen_counter'] as int?,
        peerGeneration: r['peer_generation'] as int?,
        upgraded: r['upgraded'] == 1,
      );

  /// An encrypted conversation learns who is on the other side: the
  /// certificate the peer's request or answer carried.
  ///
  /// The first time — the key id was still empty — nothing else changes. A **different** key is the peer's new
  /// one (the issuance panel's «گوشی گم شد»): the conversation moves to it and
  /// the sessions made with the old one go, as in [upsertConversation]. The
  /// caller has already refused a certificate older than [peerGeneration].
  Future<void> bindCertPeer({
    required String phone,
    required String peerKeyId,
    required Uint8List cert,
    required int generation,
  }) => db.transaction((txn) async {
    final existing = await txn.query(
      'sm_conversations',
      columns: ['peer_key_id', 'peer_generation'],
      where: 'phone = ?',
      whereArgs: [phone],
    );
    if (existing.isEmpty) return;
    final known = existing.first['peer_key_id'] as String?;
    final stored = existing.first['peer_generation'] as int?;
    await txn.update(
      'sm_conversations',
      {
        'peer_key_id': peerKeyId,
        'peer_public': cert,
        'peer_generation': stored == null || generation > stored
            ? generation
            : stored,
      },
      where: 'phone = ?',
      whereArgs: [phone],
    );
    if (known != null && known.isNotEmpty && known != peerKeyId) {
      await txn.update(
        'sm_conversations',
        {'seen_sid': null, 'seen_counter': null},
        where: 'phone = ?',
        whereArgs: [phone],
      );
      await txn.delete('sm_sessions', where: 'phone = ?', whereArgs: [phone]);
    }
  });

  /// Creates the conversation, or re-binds an existing one to [peerPublic]
  /// (the peer's key changed — a re-issued key file). Re-binding drops the
  /// sessions made with the old key.
  Future<void> upsertConversation({
    required String phone,
    required String name,
    required String peerKeyId,
    required Uint8List peerPublic,
    required String ownKeyId,
    required int now,
    bool listed = true,
  }) => db.transaction((txn) async {
    final existing = await txn.query(
      'sm_conversations',
      columns: ['peer_key_id', 'own_key_id'],
      where: 'phone = ?',
      whereArgs: [phone],
    );
    if (existing.isEmpty) {
      await txn.insert('sm_conversations', {
        'phone': phone,
        'name': name,
        'peer_key_id': peerKeyId,
        'peer_public': peerPublic,
        'own_key_id': ownKeyId,
        'created_at': now,
        'last_at': now,
        'listed': listed ? 1 : 0,
      });
      return;
    }
    final row = existing.first;
    if (row['peer_key_id'] == peerKeyId && row['own_key_id'] == ownKeyId) {
      await txn.update(
        'sm_conversations',
        {'name': name, if (listed) 'listed': 1},
        where: 'phone = ?',
        whereArgs: [phone],
      );
      return;
    }
    await txn.update(
      'sm_conversations',
      {
        'name': name,
        'peer_key_id': peerKeyId,
        'peer_public': peerPublic,
        'own_key_id': ownKeyId,
        'seen_sid': null,
        'seen_counter': null,
      },
      where: 'phone = ?',
      whereArgs: [phone],
    );
    await txn.delete('sm_sessions', where: 'phone = ?', whereArgs: [phone]);
  });

  /// A conversation without a key (a hidden contact reached by plain SMS);
  /// an existing one — keyed or not — only takes the name.
  Future<void> ensurePlainConversation({
    required String phone,
    required String name,
    required int now,
  }) async {
    final inserted = await db.insert('sm_conversations', {
      'phone': phone,
      'name': name,
      'created_at': now,
      'last_at': now,
    }, conflictAlgorithm: cipher.ConflictAlgorithm.ignore);
    if (inserted == 0) await rename(phone, name);
  }

  Future<void> rename(String phone, String name) => db.update(
    'sm_conversations',
    {'name': name},
    where: 'phone = ?',
    whereArgs: [phone],
  );

  Future<void> touchConversation(String phone, int at, {bool unread = false}) =>
      db.rawUpdate(
        'UPDATE sm_conversations SET last_at = MAX(last_at, ?), '
        'unread = unread + ? WHERE phone = ?',
        [at, unread ? 1 : 0, phone],
      );

  Future<void> clearUnread(String phone) => db.update(
    'sm_conversations',
    {'unread': 0},
    where: 'phone = ?',
    whereArgs: [phone],
  );

  Future<void> setSeenMark(String phone, int sid, int counter) => db.update(
    'sm_conversations',
    {'seen_sid': sid, 'seen_counter': counter},
    where: 'phone = ?',
    whereArgs: [phone],
  );

  /// The conversation and everything in it: messages, sessions.
  Future<void> deleteConversation(String phone) => db.transaction((txn) async {
    for (final table in const [
      'sm_messages',
      'sm_sessions',
      'sm_delete_controls',
    ]) {
      await txn.delete(table, where: 'phone = ?', whereArgs: [phone]);
    }
    await txn.delete(
      'sm_conversations',
      where: 'phone = ?',
      whereArgs: [phone],
    );
  });

  // ── Sessions ─────────────────────────────────────────────────────────────

  /// Whether [phone]'s conversation is waiting for its secure channel: an
  /// encrypted conversation with no session yet **and** something under way
  /// — our request sent, or a message queued. One just opened with nothing
  /// said is not waiting for anything («در حال برقراری کانال امن» there was
  /// untrue).
  Future<bool> awaitingSession(String phone) async {
    final c = await conversation(phone);
    if (c == null || !c.encrypted) return false;
    final all = await sessions(phone);
    if (all.any((s) => !s.pending)) return false;
    return all.any((s) => s.pending) || (await queued(phone)).isNotEmpty;
  }

  Future<List<StoredSession>> sessions(String phone) async {
    final rows = await db.query(
      'sm_sessions',
      where: 'phone = ?',
      whereArgs: [phone],
      orderBy: 'created_at DESC',
    );
    return [
      for (final r in rows)
        StoredSession(
          phone: r['phone'] as String,
          sid: r['sid'] as int,
          pending: r['pending'] == 1,
          state: r['state'] as Uint8List,
          createdAt: r['created_at'] as int,
          kind: r['kind'] as String,
          offeredAt: r['offered_at'] as int?,
          sendFailed: r['send_failed'] == 1,
        ),
    ];
  }

  Future<void> putSession(cipher.DatabaseExecutor txn, StoredSession session) =>
      txn.insert('sm_sessions', {
        'phone': session.phone,
        'sid': session.sid,
        'pending': session.pending ? 1 : 0,
        'state': session.state,
        'created_at': session.createdAt,
        'kind': session.kind,
        'offered_at': session.offeredAt,
        'send_failed': session.sendFailed ? 1 : 0,
      }, conflictAlgorithm: cipher.ConflictAlgorithm.replace);

  /// Deletes all but the newest [keep] [SessionKind.pqStandby] sessions.
  Future<void> keepNewestStandby(
    cipher.DatabaseExecutor txn,
    String phone, {
    required int keep,
  }) => txn.rawDelete(
    '''
    DELETE FROM sm_sessions WHERE phone = ? AND kind = ? AND sid NOT IN
      (SELECT sid FROM sm_sessions WHERE phone = ? AND kind = ?
        ORDER BY created_at DESC LIMIT ?)
    ''',
    [phone, SessionKind.pqStandby, phone, SessionKind.pqStandby, keep],
  );

  /// A [SessionKind.pqStandby] session the offerer was heard on: from now on
  /// the one we send on.
  Future<void> setSessionKind(
    cipher.DatabaseExecutor txn,
    String phone,
    int sid,
    String kind,
  ) => txn.update(
    'sm_sessions',
    {'kind': kind},
    where: 'phone = ? AND sid = ?',
    whereArgs: [phone, sid],
  );

  /// Our upgrade offer went out on session [sid] at [at].
  Future<void> setOfferedAt(
    cipher.DatabaseExecutor txn,
    String phone,
    int sid,
    int? at,
  ) => txn.update(
    'sm_sessions',
    {'offered_at': at, 'send_failed': 0},
    where: 'phone = ? AND sid = ?',
    whereArgs: [phone, sid],
  );

  /// When the newest message from [phone] arrived (ms), if any.
  Future<int?> lastReceivedAt(String phone) async {
    final rows = await db.rawQuery(
      'SELECT MAX(timestamp) AS at FROM sm_messages '
      'WHERE phone = ? AND outgoing = 0',
      [phone],
    );
    return rows.first['at'] as int?;
  }

  /// What the radio said about the control SMS session [sid] sent last.
  Future<bool> markSendFailed(String phone, int sid, bool failed) async =>
      await db.update(
        'sm_sessions',
        {'send_failed': failed ? 1 : 0},
        where: 'phone = ? AND sid = ?',
        whereArgs: [phone, sid],
      ) >
      0;

  /// See [SecureChannelInfo].
  Future<SecureChannelInfo> channelInfo(String phone) async {
    final rows = await db.query(
      'sm_sessions',
      columns: ['pending', 'kind', 'created_at', 'offered_at', 'send_failed'],
      where: 'phone = ?',
      whereArgs: [phone],
      orderBy: 'created_at DESC',
    );
    final pending = rows.where((r) => r['pending'] == 1).firstOrNull;
    final live = rows
        .where((r) => r['pending'] == 0 && r['kind'] != SessionKind.pqStandby)
        .firstOrNull;
    final offerer = rows
        .where(
          (r) => r['pending'] == 0 && r['kind'] == SessionKind.certInitiated,
        )
        .firstOrNull;
    return SecureChannelInfo(
      established: live != null,
      pendingSince: pending?['created_at'] as int?,
      requestFailed: pending?['send_failed'] == 1,
      upgraded: rows.any((r) => r['kind'] == SessionKind.pq),
      sessionSince: live?['created_at'] as int?,
      canOfferUpgrade: offerer != null,
      upgradeOfferedAt: offerer?['offered_at'] as int?,
      upgradeOfferFailed: offerer?['send_failed'] == 1,
    );
  }

  Future<void> saveSession(StoredSession session) => putSession(db, session);

  /// Replaces only the ratchet state, keeping when the session was made.
  Future<void> updateSessionState(
    cipher.DatabaseExecutor txn,
    String phone,
    int sid,
    Uint8List state,
  ) => txn.update(
    'sm_sessions',
    {'state': state},
    where: 'phone = ? AND sid = ?',
    whereArgs: [phone, sid],
  );

  Future<void> deleteSession(String phone, int sid) => db.delete(
    'sm_sessions',
    where: 'phone = ? AND sid = ?',
    whereArgs: [phone, sid],
  );

  /// How many answered session requests [recordAnswered] remembers. A few
  /// per conversation are made in its whole life; this bounds the table
  /// against a flood of forged ones, which are never recorded anyway — only
  /// a request whose certificate the authority signed is answered.
  static const answeredLimit = 10000;

  /// Whether a session request with this [digest] (SHA-256 of its text) was
  /// answered before. A request is never sent twice — a lost one is asked
  /// again with a new one — so a request seen before is a replay: answered,
  /// it would make a session only we hold, and every message after it would
  /// go out on that session, unreadable to the peer.
  Future<bool> wasAnswered(String digest) async => (await db.query(
    'sm_answered_requests',
    columns: ['digest'],
    where: 'digest = ?',
    whereArgs: [digest],
  )).isNotEmpty;

  Future<void> recordAnswered(String digest, int at) =>
      db.transaction((txn) async {
        await txn.insert('sm_answered_requests', {
          'digest': digest,
          'answered_at': at,
        }, conflictAlgorithm: cipher.ConflictAlgorithm.ignore);
        await txn.rawDelete(
          '''
          DELETE FROM sm_answered_requests WHERE digest NOT IN
            (SELECT digest FROM sm_answered_requests
              ORDER BY answered_at DESC LIMIT ?)
          ''',
          [answeredLimit],
        );
      });

  /// Keeps the newest [keep] established sessions (delayed messages of an
  /// older one can still be read) and every pending handshake.
  Future<void> pruneSessions(String phone, {int keep = 3}) => db.rawDelete(
    '''
    DELETE FROM sm_sessions WHERE phone = ? AND pending = 0 AND sid NOT IN
      (SELECT sid FROM sm_sessions WHERE phone = ? AND pending = 0
        ORDER BY created_at DESC LIMIT ?)
    ''',
    [phone, phone, keep],
  );

  // ── Messages ─────────────────────────────────────────────────────────────

  /// A conversation's messages, oldest first. With [limit], only the newest
  /// [limit] of them — the window the conversation screen pages back through.
  Future<List<SecureMessage>> messages(String phone, {int? limit}) async {
    final rows = await db.query(
      'sm_messages',
      where: 'phone = ?',
      whereArgs: [phone],
      orderBy: limit == null
          ? 'timestamp, rowid'
          : 'timestamp DESC, rowid DESC',
      limit: limit,
    );
    final list = rows.map(SecureMessage.fromRow).toList();
    return limit == null ? list : list.reversed.toList();
  }

  Future<SecureMessage?> message(String id) async {
    final rows = await db.query(
      'sm_messages',
      where: 'id = ?',
      whereArgs: [id],
    );
    return rows.isEmpty ? null : SecureMessage.fromRow(rows.first);
  }

  Future<List<SecureMessage>> queued(String phone) async {
    final rows = await db.query(
      'sm_messages',
      where: 'phone = ? AND outgoing = 1 AND status = ?',
      whereArgs: [phone, SecureMessageStatus.queued.name],
      orderBy: 'timestamp, rowid',
    );
    return rows.map(SecureMessage.fromRow).toList();
  }

  Future<void> insertMessage(cipher.DatabaseExecutor txn, SecureMessage m) =>
      txn.insert('sm_messages', {
        'id': m.id,
        'phone': m.phone,
        'outgoing': m.outgoing ? 1 : 0,
        'body': m.body,
        'timestamp': m.timestamp,
        'status': m.status.name,
        'sid': m.sid,
        'counter': m.counter,
        'delete_after_seen': m.deleteAfterSeen ? 1 : 0,
        'seen_at': m.seenAt,
        'parts': m.parts,
        'plain': m.plain ? 1 : 0,
        'ttl': m.ttl,
        'sim': m.sim,
      }, conflictAlgorithm: cipher.ConflictAlgorithm.ignore);

  /// Whether this plain SMS is already stored — a carrier's second delivery,
  /// or a history row moved twice. (Encrypted ones are deduplicated by
  /// their session and counter.)
  Future<bool> hasPlain(
    String phone, {
    required bool outgoing,
    required String body,
    required int timestamp,
  }) async {
    final rows = await db.query(
      'sm_messages',
      columns: ['id'],
      where:
          'phone = ? AND outgoing = ? AND plain = 1 AND body = ? AND timestamp = ?',
      whereArgs: [phone, outgoing ? 1 : 0, body, timestamp],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<void> addMessage(SecureMessage m) => insertMessage(db, m);

  Future<void> markSending(
    cipher.DatabaseExecutor txn,
    String id, {
    required int sid,
    required int counter,
    required int parts,
    int? sim,
  }) => txn.update(
    'sm_messages',
    {
      'status': SecureMessageStatus.sending.name,
      'sid': sid,
      'counter': counter,
      'parts': parts,
      'sim': sim,
    },
    where: 'id = ?',
    whereArgs: [id],
  );

  /// The card an outgoing message is being handed to the radio on (a plain
  /// one, or a retry): see [SecureMessage.sim].
  Future<void> setMessageSim(String id, int? sim) =>
      db.update('sm_messages', {'sim': sim}, where: 'id = ?', whereArgs: [id]);

  /// Moves an outgoing message forward; never back (a late «sent» report
  /// must not undo «seen»).
  Future<bool> advanceStatus(String id, SecureMessageStatus to) async {
    final current = await message(id);
    if (current == null || !current.outgoing) return false;
    const order = [
      SecureMessageStatus.queued,
      SecureMessageStatus.sending,
      SecureMessageStatus.sent,
      SecureMessageStatus.delivered,
      SecureMessageStatus.seen,
    ];
    if (to != SecureMessageStatus.failed &&
        order.indexOf(to) <= order.indexOf(current.status)) {
      return false;
    }
    if (to == SecureMessageStatus.failed &&
        order.indexOf(current.status) >=
            order.indexOf(SecureMessageStatus.sent)) {
      return false;
    }
    await db.update(
      'sm_messages',
      {'status': to.name},
      where: 'id = ?',
      whereArgs: [id],
    );
    return true;
  }

  /// «دیده شد» from the peer: our messages of session [sid] up to [upTo].
  Future<int> markSeenByPeer(String phone, int sid, int upTo) => db.rawUpdate(
    '''
    UPDATE sm_messages SET status = ?
     WHERE phone = ? AND outgoing = 1 AND sid = ? AND counter <= ? AND status IN (?, ?, ?)
    ''',
    [
      SecureMessageStatus.seen.name,
      phone,
      sid,
      upTo,
      SecureMessageStatus.sending.name,
      SecureMessageStatus.sent.name,
      SecureMessageStatus.delivered.name,
    ],
  );

  /// Stamps incoming messages as shown; returns the ones just stamped.
  Future<List<SecureMessage>> markShown(String phone, int now) async {
    return db.transaction((txn) async {
      const filter =
          'phone = ? AND outgoing = 0 AND seen_at IS NULL AND delete_after_seen = 0';
      final rows = await txn.query(
        'sm_messages',
        where: filter,
        whereArgs: [phone],
      );
      await txn.update(
        'sm_messages',
        {'seen_at': now},
        where: filter,
        whereArgs: [phone],
      );
      return rows.map(SecureMessage.fromRow).toList();
    });
  }

  Future<void> markEphemeralShown(String phone, String id, int now) =>
      db.update(
        'sm_messages',
        {'seen_at': now},
        where:
            'phone = ? AND id = ? AND outgoing = 0 '
            'AND delete_after_seen = 1 AND seen_at IS NULL',
        whereArgs: [phone, id],
      );

  Future<void> deleteMessage(String id) =>
      db.delete('sm_messages', where: 'id = ?', whereArgs: [id]);

  Future<void> requestDeletion(SecureMessage message) =>
      db.transaction((txn) async {
        await txn.update(
          'sm_messages',
          {'delete_pending': 1},
          where: 'id = ?',
          whereArgs: [message.id],
        );
        await queueDeleteControl(
          txn,
          message.phone,
          message.sid!,
          message.counter!,
          DeleteControlKind.deleteRequest,
        );
      });

  Future<void> queueDeleteControl(
    cipher.DatabaseExecutor txn,
    String phone,
    int sid,
    int counter,
    DeleteControlKind kind, {
    bool group = false,
  }) async {
    await txn.insert(
      'sm_delete_controls',
      {
        'phone': phone,
        'sid': sid,
        'counter': counter,
        'kind': kind.name,
        'is_group': group ? 1 : 0,
      },
      conflictAlgorithm: kind == DeleteControlKind.deleteRequest
          ? cipher.ConflictAlgorithm.replace
          : cipher.ConflictAlgorithm.ignore,
    );
  }

  Future<List<StoredDeleteControl>> dueDeleteControls(int retryBefore) async {
    final rows = await db.query(
      'sm_delete_controls',
      where: 'kind != ? AND (attempted_at IS NULL OR attempted_at <= ?)',
      whereArgs: [DeleteControlKind.tombstone.name, retryBefore],
      orderBy: 'id',
    );
    return [
      for (final row in rows)
        (
          id: row['id'] as int,
          phone: row['phone'] as String,
          sid: row['sid'] as int,
          counter: row['counter'] as int,
          kind: DeleteControlKind.values.byName(row['kind'] as String),
          group: row['is_group'] == 1,
        ),
    ];
  }

  Future<void> markDeleteAttempt(cipher.DatabaseExecutor txn, int id, int at) =>
      txn.update(
        'sm_delete_controls',
        {'attempted_at': at},
        where: 'id = ?',
        whereArgs: [id],
      );

  Future<void> finishDeleteAttempt(int id, int at) => db.delete(
    'sm_delete_controls',
    where: 'id = ? AND attempted_at = ?',
    whereArgs: [id, at],
  );

  Future<bool> consumeDeletionTombstone(
    cipher.DatabaseExecutor txn,
    String phone,
    int sid,
    int counter,
  ) async =>
      await txn.delete(
        'sm_delete_controls',
        where: 'phone = ? AND sid = ? AND counter = ? AND kind = ?',
        whereArgs: [phone, sid, counter, DeleteControlKind.tombstone.name],
      ) !=
      0;

  Future<void> pruneDeletionTombstones() => db.rawDelete(
    '''
    DELETE FROM sm_delete_controls WHERE kind = ? AND NOT EXISTS (
      SELECT 1 FROM sm_sessions s
      WHERE s.phone = sm_delete_controls.phone AND s.sid = sm_delete_controls.sid
    )
  ''',
    [DeleteControlKind.tombstone.name],
  );

  Future<int> deleteIncoming(
    cipher.DatabaseExecutor txn,
    String phone,
    int sid,
    int counter,
  ) async {
    final removed = await txn.delete(
      'sm_messages',
      where: 'phone = ? AND outgoing = 0 AND sid = ? AND counter = ?',
      whereArgs: [phone, sid, counter],
    );
    if (removed > 0) {
      await txn.rawUpdate(
        '''
        UPDATE sm_conversations SET unread = (
          SELECT COUNT(*) FROM sm_messages
          WHERE phone = ? AND outgoing = 0 AND seen_at IS NULL
        ) WHERE phone = ?
      ''',
        [phone, phone],
      );
    }
    return removed;
  }

  Future<void> confirmDeletion(
    cipher.DatabaseExecutor txn,
    String phone,
    int sid,
    int counter,
  ) async {
    await txn.delete(
      'sm_delete_controls',
      where: 'phone = ? AND sid = ? AND counter = ? AND kind = ?',
      whereArgs: [phone, sid, counter, DeleteControlKind.deleteRequest.name],
    );
    await txn.delete(
      'sm_messages',
      where:
          'phone = ? AND outgoing = 1 AND sid = ? AND counter = ? '
          'AND (delete_pending = 1 OR delete_after_seen = 1)',
      whereArgs: [phone, sid, counter],
    );
  }

  /// Timed messages whose time is up (row 16), in every conversation and
  /// group. Returns how many went.
  Future<int> purgeExpired(int now) async {
    var n = await db.rawDelete(
      '''
      DELETE FROM sm_messages WHERE ttl IS NOT NULL AND (
        (outgoing = 1 AND timestamp + ttl * 1000 <= ?) OR
        (outgoing = 0 AND seen_at IS NOT NULL AND seen_at + ttl * 1000 <= ?))
      ''',
      [now, now],
    );
    final groupIds = await db.rawQuery(
      '''
      SELECT id FROM sg_messages WHERE ttl IS NOT NULL AND (
        (sender IS NULL AND timestamp + ttl * 1000 <= ?) OR
        (sender IS NOT NULL AND seen_at IS NOT NULL AND seen_at + ttl * 1000 <= ?))
      ''',
      [now, now],
    );
    if (groupIds.isNotEmpty) {
      final ids = [for (final r in groupIds) r['id'] as String];
      final marks = List.filled(ids.length, '?').join(',');
      await db.transaction((txn) async {
        await txn.delete(
          'sg_deliveries',
          where: 'message_id IN ($marks)',
          whereArgs: ids,
        );
        await txn.delete(
          'sg_messages',
          where: 'id IN ($marks)',
          whereArgs: ids,
        );
      });
      n += ids.length;
    }
    return n;
  }

  /// The soonest moment a timed message goes, or null when none is running.
  Future<int?> nextExpiry() async {
    final rows = await db.rawQuery('''
      SELECT MIN(at) AS at FROM (
        SELECT CASE WHEN outgoing = 1 THEN timestamp ELSE seen_at END + ttl * 1000 AS at
          FROM sm_messages WHERE ttl IS NOT NULL AND (outgoing = 1 OR seen_at IS NOT NULL)
        UNION ALL
        SELECT CASE WHEN sender IS NULL THEN timestamp ELSE seen_at END + ttl * 1000
          FROM sg_messages WHERE ttl IS NOT NULL AND (sender IS NULL OR seen_at IS NOT NULL))
    ''');
    return rows.isEmpty ? null : rows.first['at'] as int?;
  }

  /// «حذف پس از دیدن»: incoming messages that asked for it and were shown.
  Future<List<SecureMessage>> seenEphemeral(
    cipher.DatabaseExecutor txn,
    String? phone,
  ) async => (await txn.query(
    'sm_messages',
    where:
        'outgoing = 0 AND delete_after_seen = 1 AND seen_at IS NOT NULL'
        '${phone == null ? '' : ' AND phone = ?'}',
    whereArgs: phone == null ? null : [phone],
  )).map(SecureMessage.fromRow).toList();

  // ── Inbox (packets not processed yet) ──────────────────────────────────────

  Future<void> addToInbox(List<InboxPacket> packets, int now) async {
    final batch = db.batch();
    for (final p in packets) {
      batch.insert('sm_inbox', {
        'address': p.address,
        'body': p.body,
        'timestamp': p.timestamp,
        'received_at': now,
      }, conflictAlgorithm: cipher.ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  Future<List<InboxPacket>> inbox() async {
    final rows = await db.query('sm_inbox', orderBy: 'id');
    return [
      for (final r in rows)
        InboxPacket(
          id: r['id'] as int,
          address: r['address'] as String,
          body: r['body'] as String,
          timestamp: r['timestamp'] as int,
          attempts: r['attempts'] as int,
        ),
    ];
  }

  Future<void> removeFromInbox(int id) =>
      db.delete('sm_inbox', where: 'id = ?', whereArgs: [id]);

  Future<void> retryLater(int id) => db.rawUpdate(
    'UPDATE sm_inbox SET attempts = attempts + 1 WHERE id = ?',
    [id],
  );

  /// Settings kept in `secure_meta`.
  Future<String?> meta(String key) async {
    final rows = await db.query(
      'secure_meta',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
    );
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  Future<void> setMeta(String key, String value) => db.insert('secure_meta', {
    'key': key,
    'value': value,
  }, conflictAlgorithm: cipher.ConflictAlgorithm.replace);

  Future<void> deleteMeta(String key) =>
      db.delete('secure_meta', where: 'key = ?', whereArgs: [key]);

  /// Every `secure_meta` entry whose key starts with [prefix], keyed by the
  /// rest of the key — the per-conversation settings (`thread_sim:<phone>`).
  /// Compared with `substr`, not LIKE: `_` in a prefix is a LIKE wildcard.
  Future<Map<String, String>> metaWithPrefix(String prefix) async {
    final rows = await db.query(
      'secure_meta',
      where: 'substr(key, 1, ?) = ?',
      whereArgs: [prefix.length, prefix],
    );
    return {
      for (final r in rows)
        (r['key'] as String).substring(prefix.length): r['value'] as String,
    };
  }

  /// What «پیام‌های رمز» pins to its top (matrix row 23), in pin order:
  /// `c:<conversation phone>` and `g:<group id>`. Kept here and nowhere
  /// else — the list names conversations.
  Future<List<String>> pins() async {
    final raw = await meta('pins');
    return raw == null || raw.isEmpty ? const [] : raw.split('\n');
  }

  Future<void> setPins(List<String> pins) => setMeta('pins', pins.join('\n'));
}
