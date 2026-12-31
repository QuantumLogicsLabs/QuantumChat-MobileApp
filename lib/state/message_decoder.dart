import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../crypto/qc_crypto.dart';
import '../models/models.dart';

/// An id as the server sends it: plain text, or an object that holds one.
String? idOf(dynamic value) {
  final id = value is Map ? value['_id'] ?? value['id'] ?? value[r'$oid'] : value;
  if (id == null) return null;
  final text = '$id';
  return text.isEmpty || text == 'null' ? null : text;
}

String messageIdOf(Map<String, dynamic> raw) => idOf(raw['id'] ?? raw['_id']) ?? '';

DateTime? parseDate(dynamic value) => value is String ? DateTime.tryParse(value) : null;

/// Copies JSON that arrived over the socket into plain, typed maps.
Map<String, dynamic> jsonMap(dynamic value) {
  dynamic plain(dynamic v) => switch (v) {
        Map() => v.map((key, item) => MapEntry('$key', plain(item))),
        List() => v.map(plain).toList(),
        _ => v,
      };
  return value is Map ? Map<String, dynamic>.from(plain(value) as Map) : {};
}

/// Turns messages from the server into readable ones with the user's private
/// keys. Holds only plain data, so it can work on another isolate.
class MessageDecoder {
  const MessageDecoder({required this.myId, required this.secretKeys});

  final String myId;

  /// Secret keys by their public key, in lower case.
  final Map<String, String> secretKeys;

  /// One damaged message must not keep the rest of the chat from opening.
  List<ChatMessage> decodeAll(List<Map<String, dynamic>> rows) {
    final messages = <ChatMessage>[];
    for (final raw in rows) {
      try {
        messages.add(decode(raw));
      } catch (e) {
        debugPrint('message ${messageIdOf(raw)} skipped: $e');
      }
    }
    return messages;
  }

  ChatMessage decode(Map<String, dynamic> raw) {
    final from = idOf(raw['from']) ?? '';
    final groupId = idOf(raw['group']);
    final body = _Body.parse(_plaintext(raw, from));
    // The server deletes a view-once file as soon as somebody opens it.
    final attachment = raw['viewOnceOpenedAt'] == null ? _attachment(raw['attachment'], body.file) : null;
    final sentKind = raw['kind'] as String? ?? 'text';
    final kind = sentKind != 'text' ? sentKind : body.kind ?? (attachment != null ? 'file' : 'text');
    final reply = raw['replyTo'];

    return ChatMessage(
      id: messageIdOf(raw),
      raw: raw,
      from: from,
      to: idOf(raw['to']),
      groupId: groupId,
      text: _textFor(kind, body.text, raw),
      createdAt: parseDate(raw['createdAt']),
      deliveredAt: parseDate(raw['deliveredAt']),
      readAt: parseDate(raw['readAt']),
      editedAt: parseDate(raw['editedAt']),
      expiresAt: parseDate(raw['expiresAt']),
      deliveredTo: _userIds(raw['deliveredTo']).toSet(),
      readBy: _userIds(raw['readBy']).toSet(),
      listenedBy: _userIds(raw['listenedBy']),
      reactions: [
        for (final r in _maps(raw['reactions'])) Reaction(userId: idOf(r['user']) ?? '', emoji: _emoji(r)),
      ],
      replyToId: idOf(reply),
      replyToFrom: reply is Map ? idOf(reply['from']) : null,
      replyToText: reply is Map ? _Body.parse(_plaintext(jsonMap(reply), idOf(reply['from']) ?? '')).text : null,
      kind: kind,
      attachment: attachment,
      forwardedFrom: raw['forwardedFrom'] is Map ? ForwardedFromMeta.fromJson(jsonMap(raw['forwardedFrom'])) : null,
      editHistory: [
        for (final h in _maps(raw['editHistory']))
          if (parseDate(h['editedAt']) case final editedAt?)
            EditHistoryEntry(
              editedAt: editedAt,
              text: _Body.parse(_plaintext({...h, 'group': raw['group']}, from)).text,
            ),
      ],
      viewOnce: raw['viewOnce'] == true,
      viewOnceOpenedAt: parseDate(raw['viewOnceOpenedAt']),
      viewOnceOpenedBy: idOf(raw['viewOnceOpenedBy']),
      viewOnceMediaKind: raw['viewOnceMediaKind'] as String?,
      mentionedUserIds: _userIds(raw['mentionedUserIds']),
      pollData: body.poll,
      pollVotes: [for (final v in _maps(raw['pollVotes'])) PollVote.fromJson(v)],
      eventData: body.event,
      announcementBody: body.announcement,
      mediaCategory: raw['mediaCategory'] as String?,
      quantumAI: kind == 'ai' || kind == 'ai_note',
      timeCapsule: raw['timeCapsule'] == true,
      unlocksAt: parseDate(raw['unlocksAt']),
      locked: raw['locked'] == true,
    );
  }

  /// Public groups send plain text. Private ones hold a sealed copy for each
  /// member, and direct messages one for each side.
  String? _plaintext(Map<String, dynamic> raw, String from) {
    if (raw['group'] == null) return _open(from == myId ? raw['forSender'] : raw['forRecipient']);
    final content = raw['content'];
    if (content is String && content.isNotEmpty) return content;
    for (final copy in _maps(raw['envelopes'])) {
      if (idOf(copy['user']) == myId) return _open(copy);
    }
    return null;
  }

  /// The text inside a sealed envelope, or null when no key here opens it.
  String? _open(dynamic envelope) {
    if (envelope is! Map) return null;
    try {
      final sealed = SealedEnvelope.fromJson(Map<String, dynamic>.from(envelope));
      final key = secretKeys[sealed.targetPublicKey.toLowerCase()];
      return key == null ? null : unsealMessage(sealed, key);
    } catch (_) {
      return null;
    }
  }

  String? _emoji(Map<String, dynamic> reaction) =>
      reaction['emoji'] as String? ??
      _open(idOf(reaction['user']) == myId ? reaction['forSender'] : reaction['forRecipient']);

  /// Group files carry their key inside the sealed text instead of on the file.
  AttachmentMeta? _attachment(dynamic raw, Map<String, dynamic>? file) {
    final key = file?['key'] as String?;
    final nonce = file?['nonce'] as String?;
    if (raw is Map) return AttachmentMeta.fromJson(jsonMap(raw), groupKey: key, groupNonce: nonce);
    final id = idOf(file?['attachmentId']);
    if (file == null || id == null) return null;
    return AttachmentMeta.fromJson(
      {...file, 'id': id, 'encryption': 'secretbox'},
      groupKey: key,
      groupNonce: nonce,
    );
  }

  /// Some kinds of message say what they are without any text of their own.
  static String? _textFor(String kind, String? text, Map<String, dynamic> raw) {
    if (kind != 'shared_story' && kind != 'story_mention') return text == null || text.isEmpty ? null : text;
    final preview = raw['storyPreview'];
    final owner = preview is Map ? preview['ownerName'] as String? : null;
    final intro = kind == 'story_mention'
        ? 'Mentioned you in a story'
        : (owner == null ? 'Shared a story' : "Shared $owner's story");
    return text == null || text.isEmpty ? intro : '$intro\n$text';
  }

  static Iterable<Map<String, dynamic>> _maps(dynamic list) =>
      list is List ? list.whereType<Map>().map(Map<String, dynamic>.from) : const [];

  static List<String> _userIds(dynamic list) => [
        if (list is List)
          for (final item in list)
            if (idOf(item is Map ? item['user'] : item) case final id?) id,
      ];
}

/// What a message's plain text stands for. Groups wrap polls, events, files and
/// announcements in JSON, see `group_payload.dart`.
class _Body {
  const _Body({this.kind, this.text, this.file, this.poll, this.event, this.announcement});

  final String? kind;
  final String? text;
  final Map<String, dynamic>? file;
  final PollData? poll;
  final EventData? event;
  final String? announcement;

  factory _Body.parse(String? plaintext) {
    final plain = _Body(text: plaintext);
    if (plaintext == null || !plaintext.trimLeft().startsWith('{')) return plain;
    try {
      final json = jsonDecode(plaintext) as Map<String, dynamic>;
      if (json['__qc'] != 1) return plain;
      switch (json['type']) {
        case 'text':
          return _Body(text: json['body'] as String);
        case 'announcement':
          final body = json['body'] as String;
          return _Body(kind: 'announcement', text: body, announcement: body);
        case 'file':
          return _Body(kind: 'file', file: json);
        case 'poll':
          final poll = PollData.fromPayload(json);
          return _Body(kind: 'poll', text: poll.question, poll: poll);
        case 'event':
          final event = EventData.fromPayload(json);
          return _Body(kind: 'event', text: event.title, event: event);
      }
    } catch (_) {
      // Not one of ours: somebody simply typed a brace.
    }
    return plain;
  }
}
