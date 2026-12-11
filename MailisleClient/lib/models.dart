typedef Json = Map<String, dynamic>;

const mailContentVersion = 2;

class MailEndpoint {
  const MailEndpoint(this.host, this.port, [this.security = 'TLS']);
  final String host;
  final int port;
  final String security;
  factory MailEndpoint.fromJson(Json json) => MailEndpoint(
    json['host'] as String,
    json['port'] as int,
    json['security'] as String,
  );
  Json toJson() => {'host': host, 'port': port, 'security': security};
}

class SenderIdentity {
  const SenderIdentity(this.email, this.name, {this.signature = ''});
  final String email;
  final String name;
  final String signature;
  factory SenderIdentity.fromJson(Json json) => SenderIdentity(
    json['email'] as String,
    json['name'] as String? ?? '',
    signature: json['signature'] as String? ?? '',
  );
  Json toJson() => {
    'email': email,
    'name': name,
    if (signature.isNotEmpty) 'signature': signature,
  };
}

class MailAccount {
  const MailAccount({
    required this.id,
    required this.name,
    required this.email,
    required this.providerId,
    required this.imap,
    required this.smtp,
    required this.username,
    required this.authType,
    required this.identities,
    required this.updatedAt,
    this.saveSentCopy = false,
    this.protocol = 'IMAP_SMTP',
    this.jmapUrl,
    this.signature = '',
  });
  final String id, name, email, providerId, username, authType, protocol;
  final String? jmapUrl;
  final String signature;
  final MailEndpoint imap, smtp;
  final List<SenderIdentity> identities;
  final int updatedAt;
  final bool saveSentCopy;
  factory MailAccount.fromJson(Json j) => MailAccount(
    id: j['id'],
    name: j['name'],
    email: j['email'],
    providerId: j['providerId'],
    imap: MailEndpoint.fromJson(j['imap']),
    smtp: MailEndpoint.fromJson(j['smtp']),
    username: j['username'],
    authType: j['authType'],
    identities: (j['identities'] as List)
        .map((e) => SenderIdentity.fromJson(e))
        .toList(),
    updatedAt: j['updatedAt'],
    saveSentCopy: j['saveSentCopy'] ?? false,
    protocol: j['protocol'] ?? 'IMAP_SMTP',
    jmapUrl: j['jmapUrl'],
    signature: j['signature'] as String? ?? '',
  );
  Json toJson() => {
    'id': id,
    'name': name,
    'email': email,
    'providerId': providerId,
    'protocol': protocol,
    if (jmapUrl != null) 'jmapUrl': jmapUrl,
    'imap': imap.toJson(),
    'smtp': smtp.toJson(),
    'username': username,
    'authType': authType,
    'identities': identities.map((e) => e.toJson()).toList(),
    'updatedAt': updatedAt,
    'saveSentCopy': saveSentCopy,
    if (signature.isNotEmpty) 'signature': signature,
  };
}

class ProviderPreset {
  const ProviderPreset(
    this.id,
    this.name,
    this.imap,
    this.smtp,
    this.hint, {
    this.protocol = 'IMAP_SMTP',
    this.jmapUrl,
  });
  final String id, name, hint, protocol;
  final String? jmapUrl;
  final MailEndpoint? imap, smtp;
  factory ProviderPreset.fromJson(Json j) => ProviderPreset(
    j['id'],
    j['name'],
    j['imap'] == null ? null : MailEndpoint.fromJson(j['imap']),
    j['smtp'] == null ? null : MailEndpoint.fromJson(j['smtp']),
    j['hint'],
    protocol: j['protocol'] ?? 'IMAP_SMTP',
    jmapUrl: j['jmapUrl'],
  );
}

class MailSummary {
  const MailSummary({
    required this.id,
    required this.accountId,
    required this.accountName,
    required this.accountEmail,
    required this.folder,
    required this.subject,
    required this.from,
    required this.receivedAt,
    required this.unread,
    this.to = const [],
    this.cc = const [],
    this.replyTo = const [],
    this.messageId,
    this.inReplyTo,
    this.outgoing = false,
    this.starred = false,
    this.inTrash = false,
    this.attachmentNames = const [],
  });
  final String id, accountId, accountName, accountEmail, folder, subject;
  final SenderIdentity from;
  final int receivedAt;
  final bool unread;
  final List<SenderIdentity> to, cc, replyTo;
  final String? messageId, inReplyTo;
  final bool outgoing, starred, inTrash;
  final List<String> attachmentNames;
  factory MailSummary.fromJson(Json j) => MailSummary(
    id: j['id'],
    accountId: j['accountId'],
    accountName: j['accountName'],
    accountEmail: j['accountEmail'],
    folder: j['folder'],
    subject: j['subject'],
    from: SenderIdentity.fromJson(j['from']),
    receivedAt: j['receivedAt'],
    unread: j['unread'],
    to: (j['to'] as List? ?? [])
        .map((e) => SenderIdentity.fromJson(e))
        .toList(),
    cc: (j['cc'] as List? ?? [])
        .map((e) => SenderIdentity.fromJson(e))
        .toList(),
    replyTo: (j['replyTo'] as List? ?? [])
        .map((e) => SenderIdentity.fromJson(e))
        .toList(),
    messageId: j['messageId'],
    inReplyTo: j['inReplyTo'],
    outgoing: j['outgoing'] ?? false,
    starred: j['starred'] ?? false,
    inTrash: j['inTrash'] ?? false,
    attachmentNames: (j['attachmentNames'] as List? ?? []).cast<String>(),
  );
  Json toJson() => {
    'id': id,
    'accountId': accountId,
    'accountName': accountName,
    'accountEmail': accountEmail,
    'folder': folder,
    'subject': subject,
    'from': from.toJson(),
    'receivedAt': receivedAt,
    'unread': unread,
    'to': to.map((e) => e.toJson()).toList(),
    'cc': cc.map((e) => e.toJson()).toList(),
    'replyTo': replyTo.map((e) => e.toJson()).toList(),
    'messageId': messageId,
    'inReplyTo': inReplyTo,
    'outgoing': outgoing,
    'starred': starred,
    'inTrash': inTrash,
    if (attachmentNames.isNotEmpty) 'attachmentNames': attachmentNames,
  };
  MailSummary withUnread(bool value) => withFlags(unread: value);

  MailSummary withFlags({bool? unread, bool? starred}) => MailSummary(
    id: id,
    accountId: accountId,
    accountName: accountName,
    accountEmail: accountEmail,
    folder: folder,
    subject: subject,
    from: from,
    receivedAt: receivedAt,
    unread: unread ?? this.unread,
    to: to,
    cc: cc,
    replyTo: replyTo,
    messageId: messageId,
    inReplyTo: inReplyTo,
    outgoing: outgoing,
    starred: starred ?? this.starred,
    inTrash: inTrash,
    attachmentNames: attachmentNames,
  );
}

class ChatConversation {
  const ChatConversation({
    required this.id,
    required this.accountId,
    required this.accountName,
    required this.accountEmail,
    required this.participants,
    required this.title,
    required this.lastSubject,
    required this.lastAt,
    this.unreadCount = 0,
    this.messageCount = 0,
    this.blindCopy = false,
    this.lastOutgoing = false,
    this.accountIds = const [],
    this.legacyConversationIds = const {},
    this.draftTo = const [],
    this.draftCc = const [],
    this.category = 'PEOPLE',
  });
  final String id, accountId, accountName, accountEmail, title, lastSubject;
  final String category;
  final List<SenderIdentity> participants;
  final int lastAt, unreadCount, messageCount;
  final bool blindCopy, lastOutgoing;
  final List<String> draftTo, draftCc;
  final List<String> accountIds;
  final Map<String, List<String>> legacyConversationIds;
  String get contactEmail =>
      participants.firstOrNull?.email.trim().toLowerCase() ?? '';
  bool includesAccount(String id) =>
      accountIds.isEmpty ? accountId == id : accountIds.contains(id);

  ChatConversation withSendingAccount(MailAccount account) {
    if (accountId == account.id &&
        accountName == account.name &&
        accountEmail == account.email) {
      return this;
    }
    return ChatConversation(
      id: id,
      accountId: account.id,
      accountName: account.name,
      accountEmail: account.email,
      participants: participants,
      title: title,
      lastSubject: lastSubject,
      lastAt: lastAt,
      unreadCount: unreadCount,
      messageCount: messageCount,
      blindCopy: blindCopy,
      lastOutgoing: lastOutgoing,
      accountIds: accountIds,
      legacyConversationIds: legacyConversationIds,
      draftTo: draftTo,
      draftCc: draftCc,
      category: category,
    );
  }

  factory ChatConversation.fromJson(Json j) => ChatConversation(
    id: j['id'],
    accountId: j['accountId'],
    accountName: j['accountName'],
    accountEmail: j['accountEmail'],
    participants: (j['participants'] as List)
        .map((e) => SenderIdentity.fromJson(e))
        .toList(),
    title: j['title'],
    lastSubject: j['lastSubject'],
    lastAt: j['lastAt'],
    unreadCount: j['unreadCount'] ?? 0,
    messageCount: j['messageCount'] ?? 0,
    blindCopy: j['blindCopy'] ?? false,
    lastOutgoing: j['lastOutgoing'] ?? false,
    accountIds: (j['accountIds'] as List? ?? [j['accountId']]).cast<String>(),
    legacyConversationIds: (j['legacyConversationIds'] as Map? ?? {}).map(
      (key, value) => MapEntry(key as String, (value as List).cast<String>()),
    ),
    category: j['category'] as String? ?? 'PEOPLE',
  );
  Json toJson() => {
    'id': id,
    'accountId': accountId,
    'accountName': accountName,
    'accountEmail': accountEmail,
    'participants': participants.map((e) => e.toJson()).toList(),
    'title': title,
    'lastSubject': lastSubject,
    'lastAt': lastAt,
    'unreadCount': unreadCount,
    'messageCount': messageCount,
    'blindCopy': blindCopy,
    'lastOutgoing': lastOutgoing,
    'accountIds': accountIds,
    'legacyConversationIds': legacyConversationIds,
    if (category != 'PEOPLE') 'category': category,
  };
}

class ContactSuggestion {
  const ContactSuggestion({
    required this.email,
    required this.name,
    required this.lastAt,
    required this.messageCount,
    this.category = 'PEOPLE',
  });
  final String email, name, category;
  final int lastAt, messageCount;
  factory ContactSuggestion.fromJson(Json j) => ContactSuggestion(
    email: j['email'] as String,
    name: j['name'] as String? ?? '',
    lastAt: j['lastAt'] as int? ?? 0,
    messageCount: j['messageCount'] as int? ?? 0,
    category: j['category'] as String? ?? 'PEOPLE',
  );
}

class BatchMailFailure {
  const BatchMailFailure(this.id, this.message);
  final String id, message;
  factory BatchMailFailure.fromJson(Json j) =>
      BatchMailFailure(j['id'] as String, j['message'] as String? ?? '');
}

class BatchMailResult {
  const BatchMailResult(this.succeeded, this.failed);
  final List<String> succeeded;
  final List<BatchMailFailure> failed;
  factory BatchMailResult.fromJson(Json j) => BatchMailResult(
    (j['succeeded'] as List? ?? []).cast<String>(),
    (j['failed'] as List? ?? [])
        .map((e) => BatchMailFailure.fromJson(e as Json))
        .toList(),
  );
}

final _otpContextPattern = RegExp(
  r'(验证码|校验码|动态码|安全码|一次性密码|登录码|confirmation code|verification code|security code|passcode|one-time password|login code|\botp\b|\b2fa\b)',
  caseSensitive: false,
);
final _otpTargetedPattern = RegExp(
  r'(?:验证码|校验码|动态码|安全码|一次性密码|登录码|verification code|security code|confirmation code|passcode|login code|one-time password|\botp\b)[^0-9A-Za-z]{0,18}(\d{4,8})\b',
  caseSensitive: false,
);
final _otpSubjectDigits = RegExp(r'\b(\d{4,8})\b');
final _otpStandalone6 = RegExp(r'(?:^|\s)(\d{6})(?:\s|$|[。.!！,，])', multiLine: true);

String? extractVerificationCode(String subject, [String? bodyText]) {
  final combined = '$subject\n${bodyText ?? ''}';
  if (!_otpContextPattern.hasMatch(combined)) return null;
  final targeted = _otpTargetedPattern.firstMatch(combined);
  if (targeted != null) return targeted.group(1);
  final fromSubject = _otpSubjectDigits.firstMatch(subject);
  if (fromSubject != null) return fromSubject.group(1);
  return _otpStandalone6.firstMatch(bodyText ?? '')?.group(1);
}

class ChatEntry {
  const ChatEntry(
    this.id,
    this.conversationId,
    this.summary,
    this.outgoing,
    this.blindCopy,
    this.detail, {
    this.participants = const [],
  });
  final String id, conversationId;
  final MailSummary summary;
  final bool outgoing, blindCopy;
  final MailDetail? detail;
  final List<SenderIdentity> participants;
  MailDetail? get cachedDetail {
    final cached = detail;
    return cached != null &&
            (outgoing || cached.contentVersion >= mailContentVersion)
        ? cached
        : null;
  }

  factory ChatEntry.fromJson(Json j) => ChatEntry(
    j['id'],
    j['conversationId'],
    MailSummary.fromJson(j['summary']),
    j['outgoing'],
    j['blindCopy'] ?? false,
    j['detail'] == null ? null : MailDetail.fromJson(j['detail']),
    participants: (j['participants'] as List? ?? [])
        .map((e) => SenderIdentity.fromJson(e))
        .toList(),
  );
}

class MailAttachment {
  const MailAttachment(
    this.part,
    this.name,
    this.contentType,
    this.size, {
    this.contentId,
    this.inline = false,
    this.downloadMessageId,
  });
  final String part, name, contentType;
  final int size;
  final String? contentId;
  final String? downloadMessageId;
  final bool inline;
  factory MailAttachment.fromJson(Json j) => MailAttachment(
    j['part'],
    j['name'],
    j['contentType'],
    j['size'],
    contentId: j['contentId'],
    inline: j['inline'] ?? false,
    downloadMessageId: j['downloadMessageId'],
  );
}

class MailDetail {
  const MailDetail(
    this.summary,
    this.to,
    this.cc,
    this.bodyText,
    this.bodyHtml,
    this.attachments,
    this.messageId, {
    this.contentVersion = 0,
  });
  final int contentVersion;
  final MailSummary summary;
  final List<SenderIdentity> to, cc;
  final String bodyText;
  final String? bodyHtml, messageId;
  final List<MailAttachment> attachments;
  factory MailDetail.fromJson(Json j) => MailDetail(
    MailSummary.fromJson(j['summary']),
    (j['to'] as List).map((e) => SenderIdentity.fromJson(e)).toList(),
    (j['cc'] as List).map((e) => SenderIdentity.fromJson(e)).toList(),
    j['bodyText'],
    j['bodyHtml'],
    (j['attachments'] as List).map((e) => MailAttachment.fromJson(e)).toList(),
    j['messageId'],
    contentVersion: j['contentVersion'] ?? 0,
  );
}
