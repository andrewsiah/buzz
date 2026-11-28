import 'package:crypto/crypto.dart' as crypto;
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../../shared/relay/relay.dart';

/// Kind of a file waiting in the outbox. Mirrors the composer's kinds.
enum OutboxAttachmentKind { image, video, voiceNote, file }

/// One file of an outgoing message, copied into the outbox folder at Send.
///
/// [imeta] and [markdown] are filled in once the file is uploaded, so a
/// relaunch never uploads a finished file twice.
@immutable
class OutboxAttachment {
  final String path;
  final OutboxAttachmentKind kind;
  final String? filename;
  final int? durationMs;
  final List<double> waveform;
  final int? width;
  final int? height;
  final String? uploadedUrl;
  final List<String>? imeta;
  final String? markdown;

  const OutboxAttachment({
    required this.path,
    required this.kind,
    this.filename,
    this.durationMs,
    this.waveform = const [],
    this.width,
    this.height,
    this.uploadedUrl,
    this.imeta,
    this.markdown,
  });

  bool get isUploaded => imeta != null && markdown != null;

  OutboxAttachment withPath(String value) => OutboxAttachment(
    path: value,
    kind: kind,
    filename: filename,
    durationMs: durationMs,
    waveform: waveform,
    width: width,
    height: height,
    uploadedUrl: uploadedUrl,
    imeta: imeta,
    markdown: markdown,
  );

  OutboxAttachment uploaded({
    required String url,
    required List<String> imeta,
    required String markdown,
  }) => OutboxAttachment(
    path: path,
    kind: kind,
    filename: filename,
    durationMs: durationMs,
    waveform: waveform,
    width: width,
    height: height,
    uploadedUrl: url,
    imeta: imeta,
    markdown: markdown,
  );

  Map<String, dynamic> toJson() => {
    'path': path,
    'kind': kind.name,
    'filename': ?filename,
    'durationMs': ?durationMs,
    if (waveform.isNotEmpty) 'waveform': waveform,
    'width': ?width,
    'height': ?height,
    'uploadedUrl': ?uploadedUrl,
    'imeta': ?imeta,
    'markdown': ?markdown,
  };

  factory OutboxAttachment.fromJson(Map<String, dynamic> json) =>
      OutboxAttachment(
        path: json['path'] as String,
        kind: OutboxAttachmentKind.values.byName(json['kind'] as String),
        filename: json['filename'] as String?,
        durationMs: (json['durationMs'] as num?)?.toInt(),
        waveform: [
          for (final v in (json['waveform'] as List<dynamic>? ?? const []))
            (v as num).toDouble(),
        ],
        width: (json['width'] as num?)?.toInt(),
        height: (json['height'] as num?)?.toInt(),
        uploadedUrl: json['uploadedUrl'] as String?,
        imeta: (json['imeta'] as List<dynamic>?)?.cast<String>(),
        markdown: json['markdown'] as String?,
      );
}

/// A message the user pressed Send on that the relay has not confirmed yet.
///
/// It is written to disk before the bubble appears and removed only after the
/// relay accepts the event, so leaving the chat, backgrounding, killing the
/// app or losing the network never drops it. [createdAt] is fixed at Send and
/// the event is signed once and stored ([signed]), so every retry publishes
/// the same event id and the relay answers a resend with "duplicate:".
@immutable
class OutboxItem {
  final String id;

  /// Relay base URL plus author pubkey; only that community/identity sends it.
  final String communityKey;
  final String channelId;

  /// Sent from Solo (Me), whose messages live in a separate reader.
  final bool personal;
  final int kind;
  final int createdAt;

  /// The typed text, without attachment links (those are added after upload).
  final String text;

  /// Final tags except attachment `imeta` tags.
  final List<List<String>> tags;
  final List<OutboxAttachment> attachments;
  final NostrEvent? signed;
  final int attempts;
  final bool failed;
  final String? lastError;

  const OutboxItem({
    required this.id,
    required this.communityKey,
    required this.channelId,
    required this.personal,
    required this.kind,
    required this.createdAt,
    required this.text,
    required this.tags,
    this.attachments = const [],
    this.signed,
    this.attempts = 0,
    this.failed = false,
    this.lastError,
  });

  /// Stable stand-in id for the bubble shown before the event is signed.
  String get placeholderId => outboxPlaceholderId(id);

  /// The id of whatever bubble currently represents this message.
  String get displayedEventId => signed?.id ?? placeholderId;

  bool get allUploaded => attachments.every((a) => a.isUploaded);

  OutboxItem copyWith({
    List<OutboxAttachment>? attachments,
    NostrEvent? signed,
    int? attempts,
    bool? failed,
    String? lastError,
    bool clearError = false,
  }) => OutboxItem(
    id: id,
    communityKey: communityKey,
    channelId: channelId,
    personal: personal,
    kind: kind,
    createdAt: createdAt,
    text: text,
    tags: tags,
    attachments: attachments ?? this.attachments,
    signed: signed ?? this.signed,
    attempts: attempts ?? this.attempts,
    failed: failed ?? this.failed,
    lastError: clearError ? null : (lastError ?? this.lastError),
  );

  /// Content and tags for the real event, once every file is uploaded.
  ({String content, List<List<String>> tags}) finalContentAndTags() {
    var content = text;
    final media = <List<String>>[];
    for (final attachment in attachments) {
      final markdown = attachment.markdown;
      final imeta = attachment.imeta;
      if (markdown == null || imeta == null) {
        throw StateError('Attachment ${attachment.path} is not uploaded');
      }
      content += '\n$markdown';
      media.add(imeta);
    }
    return (content: content, tags: [...tags, ...media]);
  }

  /// What the chat shows before the event exists: the same text, tags and
  /// time, with each file pointing at its local copy through
  /// [outboxLocalMediaUrl] (see `LocalMediaAliases`).
  NostrEvent placeholder(String authorPubkey) {
    var content = text;
    final media = <List<String>>[];
    for (var i = 0; i < attachments.length; i++) {
      final attachment = attachments[i];
      if (attachment.isUploaded) {
        content += '\n${attachment.markdown}';
        media.add(attachment.imeta!);
        continue;
      }
      final url = outboxLocalMediaUrl(id, i, attachment);
      // Only images preview locally; other files show as a file link until
      // their upload finishes, so no player tries to stream a local stand-in.
      final mime = attachment.kind == OutboxAttachmentKind.image
          ? outboxMimeType(attachment)
          : 'application/octet-stream';
      final label = (attachment.filename ?? 'file').replaceAll(
        RegExp(r'[\\\[\]]'),
        '',
      );
      content += switch (attachment.kind) {
        OutboxAttachmentKind.image => '\n![image]($url)',
        _ => '\n[$label]($url)',
      };
      media.add([
        'imeta',
        'url $url',
        'm $mime',
        if (attachment.width != null && attachment.height != null)
          'dim ${attachment.width}x${attachment.height}',
        if (attachment.filename != null) 'filename ${attachment.filename}',
      ]);
    }
    return NostrEvent(
      id: placeholderId,
      pubkey: authorPubkey,
      createdAt: createdAt,
      kind: kind,
      tags: [...tags, ...media],
      content: content,
      sig: '',
    );
  }

  Map<String, dynamic> toJson() => {
    'v': 1,
    'id': id,
    'communityKey': communityKey,
    'channelId': channelId,
    'personal': personal,
    'kind': kind,
    'createdAt': createdAt,
    'text': text,
    'tags': tags,
    'attachments': [for (final a in attachments) a.toJson()],
    'signed': ?signed?.toJson(),
    'attempts': attempts,
    'failed': failed,
    'lastError': ?lastError,
  };

  factory OutboxItem.fromJson(Map<String, dynamic> json) => OutboxItem(
    id: json['id'] as String,
    communityKey: json['communityKey'] as String,
    channelId: json['channelId'] as String,
    personal: json['personal'] as bool? ?? false,
    kind: (json['kind'] as num).toInt(),
    createdAt: (json['createdAt'] as num).toInt(),
    text: json['text'] as String,
    tags: [
      for (final tag in json['tags'] as List<dynamic>)
        (tag as List<dynamic>).cast<String>().toList(),
    ],
    attachments: [
      for (final a in json['attachments'] as List<dynamic>? ?? const [])
        OutboxAttachment.fromJson(a as Map<String, dynamic>),
    ],
    signed: json['signed'] == null
        ? null
        : NostrEvent.fromJson(json['signed'] as Map<String, dynamic>),
    attempts: (json['attempts'] as num?)?.toInt() ?? 0,
    failed: json['failed'] as bool? ?? false,
    lastError: json['lastError'] as String?,
  );
}

/// Placeholder bubbles get a 64-hex id like a real event, derived from the
/// outbox id so a relaunch shows the same bubble.
String outboxPlaceholderId(String itemId) =>
    crypto.sha256.convert(utf8.encode('snack-outbox:$itemId')).toString();

/// Host used for local previews. `.invalid` can never resolve, so the URL can
/// only ever be drawn from the local file.
const outboxLocalMediaHost = 'outbox.invalid';

String outboxLocalMediaUrl(
  String itemId,
  int index,
  OutboxAttachment attachment,
) {
  final dot = attachment.path.lastIndexOf('.');
  final ext = dot >= 0 && attachment.path.length - dot <= 6
      ? attachment.path.substring(dot + 1).toLowerCase()
      : 'bin';
  return 'https://$outboxLocalMediaHost/$itemId/$index.$ext';
}

String outboxMimeType(OutboxAttachment attachment) {
  final lower = attachment.path.toLowerCase();
  String byExt(Map<String, String> table, String fallback) {
    for (final entry in table.entries) {
      if (lower.endsWith(entry.key)) return entry.value;
    }
    return fallback;
  }

  return switch (attachment.kind) {
    OutboxAttachmentKind.image => byExt({
      '.png': 'image/png',
      '.gif': 'image/gif',
      '.webp': 'image/webp',
      '.heic': 'image/heic',
      '.heif': 'image/heif',
    }, 'image/jpeg'),
    OutboxAttachmentKind.video => byExt({
      '.mov': 'video/quicktime',
    }, 'video/mp4'),
    OutboxAttachmentKind.voiceNote => 'audio/mp4',
    OutboxAttachmentKind.file => 'application/octet-stream',
  };
}

/// A fresh outbox id.
String newOutboxId() => const Uuid().v4();
