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
    this.folderRoles = const {},
    this.attachmentNames = const [],
    this.snippet,
  });
  final String id, accountId, accountName, accountEmail, folder, subject;
  final SenderIdentity from;
  final int receivedAt;
  final bool unread;
  final List<SenderIdentity> to, cc, replyTo;
  final String? messageId, inReplyTo, snippet;
  final bool outgoing, starred, inTrash;
  final Map<String, String> folderRoles;
  bool get inInbox {
    final roles = folderRoles.values;
    if (inTrash || roles.contains('trash') || roles.contains('junk')) return false;
    return roles.isEmpty ? folder.toUpperCase() == 'INBOX' : roles.contains('inbox');
  }

  bool get isArchived =>
      folderRoles.containsValue('archive') && !folderRoles.containsValue('inbox');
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
    folderRoles: (j['folderRoles'] as Map? ?? {}).cast<String, String>(),
    attachmentNames: (j['attachmentNames'] as List? ?? []).cast<String>(),
    snippet: j['snippet'] as String?,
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
    if (folderRoles.isNotEmpty) 'folderRoles': folderRoles,
    if (attachmentNames.isNotEmpty) 'attachmentNames': attachmentNames,
    if (snippet != null && snippet!.isNotEmpty) 'snippet': snippet,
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
    folderRoles: folderRoles,
    attachmentNames: attachmentNames,
    snippet: snippet,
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
    this.unreadByAccount = const {},
    this.messageCount = 0,
    this.blindCopy = false,
    this.lastOutgoing = false,
    this.accountIds = const [],
    this.legacyConversationIds = const {},
    this.draftTo = const [],
    this.draftCc = const [],
    this.category = 'PEOPLE',
    this.snoozedUntil,
    this.muted = false,
    this.archived = false,
  });
  final String id, accountId, accountName, accountEmail, title, lastSubject;
  final String category;
  final int? snoozedUntil;
  final bool muted, archived;
  final List<SenderIdentity> participants;
  final int lastAt, unreadCount, messageCount;
  final Map<String, int> unreadByAccount;
  final bool blindCopy, lastOutgoing;
  final List<String> draftTo, draftCc;
  final List<String> accountIds;
  final Map<String, List<String>> legacyConversationIds;
  String get contactEmail =>
      participants.firstOrNull?.email.trim().toLowerCase() ?? '';
  bool includesAccount(String id) =>
      accountIds.isEmpty ? accountId == id : accountIds.contains(id);
  int unreadForAccount(String? id) => id == null || unreadByAccount.isEmpty
      ? unreadCount
      : (unreadByAccount[id] ?? 0);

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
      unreadByAccount: unreadByAccount,
      messageCount: messageCount,
      blindCopy: blindCopy,
      lastOutgoing: lastOutgoing,
      accountIds: accountIds,
      legacyConversationIds: legacyConversationIds,
      draftTo: draftTo,
      draftCc: draftCc,
      category: category,
      snoozedUntil: snoozedUntil,
      muted: muted,
      archived: archived,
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
    unreadByAccount: (j['unreadByAccount'] as Map? ?? {}).cast<String, int>(),
    messageCount: j['messageCount'] ?? 0,
    blindCopy: j['blindCopy'] ?? false,
    lastOutgoing: j['lastOutgoing'] ?? false,
    accountIds: (j['accountIds'] as List? ?? [j['accountId']]).cast<String>(),
    legacyConversationIds: (j['legacyConversationIds'] as Map? ?? {}).map(
      (key, value) => MapEntry(key as String, (value as List).cast<String>()),
    ),
    category: j['category'] as String? ?? 'PEOPLE',
    snoozedUntil: (j['snoozedUntil'] as num?)?.toInt(),
    muted: j['muted'] as bool? ?? false,
    archived: j['archived'] as bool? ?? false,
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
    if (unreadByAccount.isNotEmpty) 'unreadByAccount': unreadByAccount,
    'messageCount': messageCount,
    'blindCopy': blindCopy,
    'lastOutgoing': lastOutgoing,
    'accountIds': accountIds,
    'legacyConversationIds': legacyConversationIds,
    if (category != 'PEOPLE') 'category': category,
    if (snoozedUntil != null) 'snoozedUntil': snoozedUntil,
    if (muted) 'muted': muted,
    if (archived) 'archived': true,
  };
}

class UnsubscribeInfo {
  const UnsubscribeInfo({this.url, this.mailto, this.oneClick = false});
  final String? url, mailto;
  final bool oneClick;
  factory UnsubscribeInfo.fromJson(Json j) => UnsubscribeInfo(
    url: j['url'] as String?,
    mailto: j['mailto'] as String?,
    oneClick: j['oneClick'] as bool? ?? false,
  );
}

class CalendarInviteView {
  const CalendarInviteView({
    required this.summary,
    this.start,
    this.end,
    this.location,
    this.organizer,
    this.uid,
    this.method,
    this.description,
  });
  final String summary;
  final String? start, end, location, organizer, uid, method, description;
  factory CalendarInviteView.fromJson(Json j) => CalendarInviteView(
    summary: j['summary'] as String? ?? '',
    start: j['start'] as String?,
    end: j['end'] as String?,
    location: j['location'] as String?,
    organizer: j['organizer'] as String?,
    uid: j['uid'] as String?,
    method: j['method'] as String?,
    description: j['description'] as String?,
  );
}

class MailAuthStatus {
  const MailAuthStatus({this.spf, this.dkim, this.dmarc});
  final String? spf, dkim, dmarc;
  factory MailAuthStatus.fromJson(Json j) => MailAuthStatus(
    spf: j['spf'] as String?,
    dkim: j['dkim'] as String?,
    dmarc: j['dmarc'] as String?,
  );
}

class UnsubscribeResult {
  const UnsubscribeResult({
    required this.performed,
    required this.method,
    this.target,
    required this.message,
  });
  final bool performed;
  final String method, message;
  final String? target;
  factory UnsubscribeResult.fromJson(Json j) => UnsubscribeResult(
    performed: j['performed'] as bool? ?? false,
    method: j['method'] as String? ?? 'URL',
    target: j['target'] as String?,
    message: j['message'] as String? ?? '',
  );
}

class ScheduledSendView {
  const ScheduledSendView({
    required this.id,
    required this.accountId,
    required this.from,
    required this.to,
    required this.subject,
    required this.bodyPreview,
    required this.sendAt,
    required this.status,
    this.lastError,
    this.attachmentCount = 0,
  });
  final String id, accountId, from, subject, bodyPreview, status;
  final String? lastError;
  final List<String> to;
  final int sendAt, attachmentCount;
  factory ScheduledSendView.fromJson(Json j) => ScheduledSendView(
    id: j['id'] as String,
    accountId: j['accountId'] as String? ?? '',
    from: j['from'] as String? ?? '',
    to: (j['to'] as List? ?? []).cast<String>(),
    subject: j['subject'] as String? ?? '',
    bodyPreview: j['bodyPreview'] as String? ?? '',
    sendAt: (j['sendAt'] as num?)?.toInt() ?? 0,
    status: j['status'] as String? ?? 'SCHEDULED',
    lastError: j['lastError'] as String?,
    attachmentCount: (j['attachmentCount'] as num?)?.toInt() ?? 0,
  );
}

String simpleMarkdownToHtml(String source) {
  String escape(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
  String inline(String raw) {
    var out = escape(raw);
    out = out.replaceAllMapped(
      RegExp(r'\[([^\]]+)\]\((https?://[^\s)]+)\)'),
      (m) => '<a href="${m[2]}">${m[1]}</a>',
    );
    out = out.replaceAllMapped(
      RegExp(r'\*\*([^*]+)\*\*'),
      (m) => '<strong>${m[1]}</strong>',
    );
    out = out.replaceAllMapped(
      RegExp(r'(?<!\*)\*([^*]+)\*(?!\*)'),
      (m) => '<em>${m[1]}</em>',
    );
    out = out.replaceAllMapped(
      RegExp(r'`([^`]+)`'),
      (m) => '<code>${m[1]}</code>',
    );
    return out;
  }

  final buf = StringBuffer();
  var inList = false;
  for (final rawLine in source.split(RegExp(r'\r?\n'))) {
    final trimmed = rawLine.trim();
    if (trimmed.startsWith('- ') || trimmed.startsWith('* ')) {
      if (!inList) {
        buf.write('<ul>');
        inList = true;
      }
      buf.write('<li>${inline(trimmed.substring(2))}</li>');
      continue;
    }
    if (inList) {
      buf.write('</ul>');
      inList = false;
    }
    if (trimmed.isEmpty) {
      buf.write('<br>');
    } else if (trimmed.startsWith('> ')) {
      buf.write('<blockquote>${inline(trimmed.substring(2))}</blockquote>');
    } else {
      buf.write('<p>${inline(rawLine)}</p>');
    }
  }
  if (inList) buf.write('</ul>');
  return buf.toString();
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
  const BatchMailResult(this.succeeded, this.failed, [this.undoToken, this.undoCount = 0]);
  final String? undoToken;
  final int undoCount;
  final List<String> succeeded;
  final List<BatchMailFailure> failed;
  factory BatchMailResult.fromJson(Json j) => BatchMailResult(
    (j['succeeded'] as List? ?? []).cast<String>(),
    (j['failed'] as List? ?? [])
        .map((e) => BatchMailFailure.fromJson(e as Json))
        .toList(),
    j['undoToken'] as String?,
    (j['undoCount'] as num?)?.toInt() ?? 0,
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
    this.unsubscribe,
    this.calendarInvite,
    this.authStatus,
  });
  final int contentVersion;
  final MailSummary summary;
  final List<SenderIdentity> to, cc;
  final String bodyText;
  final String? bodyHtml, messageId;
  final List<MailAttachment> attachments;
  final UnsubscribeInfo? unsubscribe;
  final CalendarInviteView? calendarInvite;
  final MailAuthStatus? authStatus;

  MailDetail withTranslatedContent({
    required String bodyText,
    String? bodyHtml,
  }) => MailDetail(
    summary,
    to,
    cc,
    bodyText,
    bodyHtml,
    attachments,
    messageId,
    contentVersion: contentVersion,
    unsubscribe: unsubscribe,
    calendarInvite: calendarInvite,
    authStatus: authStatus,
  );
  factory MailDetail.fromJson(Json j) => MailDetail(
    MailSummary.fromJson(j['summary']),
    (j['to'] as List).map((e) => SenderIdentity.fromJson(e)).toList(),
    (j['cc'] as List).map((e) => SenderIdentity.fromJson(e)).toList(),
    j['bodyText'],
    j['bodyHtml'],
    (j['attachments'] as List).map((e) => MailAttachment.fromJson(e)).toList(),
    j['messageId'],
    contentVersion: j['contentVersion'] ?? 0,
    unsubscribe: j['unsubscribe'] is Json
        ? UnsubscribeInfo.fromJson(j['unsubscribe'] as Json)
        : null,
    calendarInvite: j['calendarInvite'] is Json
        ? CalendarInviteView.fromJson(j['calendarInvite'] as Json)
        : null,
    authStatus: j['authStatus'] is Json
        ? MailAuthStatus.fromJson(j['authStatus'] as Json)
        : null,
  );
}

class MailLabelView {
  const MailLabelView({
    required this.id,
    required this.name,
    required this.color,
  });
  final String id, name, color;
  factory MailLabelView.fromJson(Json j) => MailLabelView(
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? '',
    color: j['color'] as String? ?? '#145a46',
  );
}

class MailRuleView {
  const MailRuleView({
    required this.id,
    required this.name,
    required this.enabled,
    this.matchFrom,
    this.matchSubject,
    this.matchBody,
    required this.actionType,
    this.actionValue,
    this.options = const {},
  });
  final Json options;
  final String id, name, actionType;
  final bool enabled;
  final String? matchFrom, matchSubject, matchBody, actionValue;
  factory MailRuleView.fromJson(Json j) => MailRuleView(
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? '',
    enabled: j['enabled'] != false,
    matchFrom: j['matchFrom'] as String?,
    matchSubject: j['matchSubject'] as String?,
    matchBody: j['matchBody'] as String?,
    options: {
      for (final key in const [
        'matchHasAttachment',
        'actionMarkRead',
        'actionArchive',
        'actionSpam',
        'actionTrash',
        'actionMoveFolder',
        'actionLabelId',
      ])
        if (j.containsKey(key)) key: j[key],
    },
    actionType:
        j['actionType'] as String? ??
        [
          if (j['actionMarkRead'] == true) 'MARK_READ',
          if (j['actionArchive'] == true) 'ARCHIVE',
          if (j['actionTrash'] == true) 'TRASH',
          if (j['actionSpam'] == true) 'SPAM',
          if (j['actionLabelId'] != null) 'ADD_LABEL',
          if (j['actionMoveFolder'] != null) 'MOVE ${j['actionMoveFolder']}',
        ].join(' + '),
    actionValue: j['actionValue'] as String?,
  );
  Json toInputJson({bool? enabledOverride}) => {
    'name': name,
    'enabled': enabledOverride ?? enabled,
    if (matchFrom != null && matchFrom!.isNotEmpty) 'matchFrom': matchFrom,
    if (matchSubject != null && matchSubject!.isNotEmpty)
      'matchSubject': matchSubject,
    if (matchBody != null && matchBody!.isNotEmpty) 'matchBody': matchBody,
    ...options,
    if (!options.keys.any((key) => key.startsWith('action'))) ...{
      'actionType': actionType,
      if (actionValue != null && actionValue!.isNotEmpty)
        'actionValue': actionValue,
    },
  };
}

class RuleRunResult {
  const RuleRunResult({
    required this.evaluated,
    required this.matched,
    required this.applied,
    this.errors = const [],
  });
  final List<String> errors;
  final int evaluated, matched, applied;
  factory RuleRunResult.fromJson(Json j) => RuleRunResult(
    errors: (j['errors'] as List? ?? []).whereType<String>().toList(),
    evaluated: (j['evaluated'] as num?)?.toInt() ?? 0,
    matched: (j['matched'] as num?)?.toInt() ?? 0,
    applied: (j['applied'] as num?)?.toInt() ?? 0,
  );
}

class MailTemplateView {
  const MailTemplateView({
    required this.id,
    required this.name,
    this.shortcut = '',
    required this.subject,
    required this.bodyText,
    this.bodyHtml,
  });
  final String id, name, shortcut, subject, bodyText;
  final String? bodyHtml;
  factory MailTemplateView.fromJson(Json j) => MailTemplateView(
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? '',
    shortcut: j['shortcut'] as String? ?? '',
    subject: j['subject'] as String? ?? '',
    bodyText: j['bodyText'] as String? ?? '',
    bodyHtml: j['bodyHtml'] as String?,
  );
}

class ContactHistoryItem {
  const ContactHistoryItem({
    required this.id,
    required this.summary,
    required this.outgoing,
    this.sameSubject = false,
  });
  final String id;
  final MailSummary summary;
  final bool outgoing;
  final bool sameSubject;
  factory ContactHistoryItem.fromJson(Json j) => ContactHistoryItem(
    id: j['id'] as String? ?? '',
    summary: MailSummary.fromJson(j['summary'] as Json),
    outgoing: j['outgoing'] == true,
    sameSubject: j['sameSubject'] == true,
  );
}

class ContactHistoryResponse {
  const ContactHistoryResponse({
    required this.email,
    required this.conversationId,
    required this.totalCount,
    required this.entries,
    required this.accountIds,
  });
  final String email, conversationId;
  final int totalCount;
  final List<ContactHistoryItem> entries;
  final List<String> accountIds;
  factory ContactHistoryResponse.fromJson(Json j) => ContactHistoryResponse(
    email: j['email'] as String? ?? '',
    conversationId: j['conversationId'] as String? ?? '',
    totalCount: (j['totalCount'] as num?)?.toInt() ?? 0,
    entries: ((j['entries'] as List?) ?? const [])
        .map((e) => ContactHistoryItem.fromJson(e as Json))
        .toList(),
    accountIds: ((j['accountIds'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList(),
  );
}

class MailTranslation {
  const MailTranslation({
    required this.translatedSubject,
    required this.translatedText,
    this.translatedHtml,
    required this.detectedSourceLang,
    required this.targetLang,
    required this.provider,
    this.cached = false,
    this.truncated = false,
  });
  final String translatedSubject;
  final String translatedText;
  final String? translatedHtml;
  final String detectedSourceLang;
  final String targetLang;
  final String provider;
  final bool cached;
  final bool truncated;

  factory MailTranslation.fromJson(Json j) => MailTranslation(
    translatedSubject: j['translatedSubject'] as String? ?? '',
    translatedText: j['translatedText'] as String? ?? '',
    translatedHtml: j['translatedHtml'] as String?,
    detectedSourceLang: j['detectedSourceLang'] as String? ?? 'auto',
    targetLang: j['targetLang'] as String? ?? 'zh-CN',
    provider: j['provider'] as String? ?? 'google',
    cached: j['cached'] == true,
    truncated: j['truncated'] == true,
  );
}

String? extractSnippetPreview(String? bodyText) {
  if (bodyText == null || bodyText.trim().isEmpty) return null;
  final cleaned = bodyText
      .replaceAll(RegExp(r'[\u034F\u200B-\u200F\uFEFF\u00AD\u061C]'), '')
      .split(RegExp(r'\r?\n'))
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty && !line.startsWith('>'))
      .join(' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (cleaned.isEmpty) return null;
  return cleaned.length <= 160 ? cleaned : '${cleaned.substring(0, 159).trimRight()}…';
}

class MailAiSummary {
  const MailAiSummary({
    required this.summary,
    required this.keyPoints,
    required this.actionItems,
    required this.provider,
    this.cached = false,
  });
  final String summary;
  final List<String> keyPoints;
  final List<String> actionItems;
  final String provider;
  final bool cached;

  factory MailAiSummary.fromJson(Json j) => MailAiSummary(
    summary: j['summary'] as String? ?? '',
    keyPoints: ((j['keyPoints'] as List?) ?? const [])
        .map((e) => e.toString())
        .where((s) => s.trim().isNotEmpty)
        .toList(),
    actionItems: ((j['actionItems'] as List?) ?? const [])
        .map((e) => e.toString())
        .where((s) => s.trim().isNotEmpty)
        .toList(),
    provider: j['provider'] as String? ?? 'ai-gateway',
    cached: j['cached'] == true,
  );
}

class AttachmentHubItem {
  const AttachmentHubItem({
    required this.messageId,
    required this.downloadMessageId,
    required this.accountId,
    required this.accountName,
    required this.subject,
    required this.fromName,
    required this.fromEmail,
    required this.receivedAt,
    required this.part,
    required this.name,
    required this.contentType,
    required this.size,
    required this.category,
    this.needsDetail = false,
  });

  final String messageId,
      downloadMessageId,
      accountId,
      accountName,
      subject,
      fromName,
      fromEmail;
  final int receivedAt, size;
  final String? part;
  final String name, contentType, category;
  final bool needsDetail;

  String get fromLabel => fromName.trim().isNotEmpty ? fromName : fromEmail;

  factory AttachmentHubItem.fromJson(Json j) {
    final from = (j['from'] as Json?) ?? const {};
    return AttachmentHubItem(
      messageId: j['messageId'] as String? ?? '',
      downloadMessageId:
          j['downloadMessageId'] as String? ?? j['messageId'] as String? ?? '',
      accountId: j['accountId'] as String? ?? '',
      accountName: j['accountName'] as String? ?? '',
      subject: j['subject'] as String? ?? '',
      fromName: from['name'] as String? ?? '',
      fromEmail: from['email'] as String? ?? '',
      receivedAt: (j['receivedAt'] as num?)?.toInt() ?? 0,
      part: j['part'] as String?,
      name: j['name'] as String? ?? 'attachment',
      contentType: j['contentType'] as String? ?? 'application/octet-stream',
      size: (j['size'] as num?)?.toInt() ?? 0,
      category: j['category'] as String? ?? 'other',
      needsDetail: j['needsDetail'] == true,
    );
  }
}

class AttachmentHubPage {
  const AttachmentHubPage({
    required this.items,
    required this.total,
    required this.hasMore,
    required this.counts,
  });
  final List<AttachmentHubItem> items;
  final int total;
  final bool hasMore;
  final Map<String, int> counts;

  factory AttachmentHubPage.fromJson(Json j) => AttachmentHubPage(
    items: ((j['items'] as List?) ?? const [])
        .map((e) => AttachmentHubItem.fromJson(e as Json))
        .toList(),
    total: (j['total'] as num?)?.toInt() ?? 0,
    hasMore: j['hasMore'] == true,
    counts: ((j['counts'] as Map?) ?? const {}).map(
      (k, v) => MapEntry(k.toString(), (v as num?)?.toInt() ?? 0),
    ),
  );
}

class SubscriptionItem {
  const SubscriptionItem({
    required this.senderEmail,
    required this.senderName,
    required this.domain,
    required this.messageCount,
    required this.unreadCount,
    required this.latestReceivedAt,
    required this.latestSubject,
    required this.sampleMessageId,
    required this.canUnsubscribe,
    required this.oneClickUnsubscribe,
    this.unsubscribeUrl,
    required this.accountIds,
  });

  final String senderEmail, senderName, domain, latestSubject, sampleMessageId;
  final int messageCount, unreadCount, latestReceivedAt;
  final bool canUnsubscribe, oneClickUnsubscribe;
  final String? unsubscribeUrl;
  final List<String> accountIds;

  factory SubscriptionItem.fromJson(Json j) => SubscriptionItem(
    senderEmail: j['senderEmail'] as String? ?? '',
    senderName: j['senderName'] as String? ?? '',
    domain: j['domain'] as String? ?? '',
    messageCount: (j['messageCount'] as num?)?.toInt() ?? 0,
    unreadCount: (j['unreadCount'] as num?)?.toInt() ?? 0,
    latestReceivedAt: (j['latestReceivedAt'] as num?)?.toInt() ?? 0,
    latestSubject: j['latestSubject'] as String? ?? '',
    sampleMessageId: j['sampleMessageId'] as String? ?? '',
    canUnsubscribe: j['canUnsubscribe'] == true,
    oneClickUnsubscribe: j['oneClickUnsubscribe'] == true,
    unsubscribeUrl: j['unsubscribeUrl'] as String?,
    accountIds: ((j['accountIds'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList(),
  );
}

class SubscriptionHubPage {
  const SubscriptionHubPage({
    required this.items,
    required this.totalSenders,
    required this.totalMessages,
  });

  final List<SubscriptionItem> items;
  final int totalSenders, totalMessages;

  factory SubscriptionHubPage.fromJson(Json j) => SubscriptionHubPage(
    items: ((j['items'] as List?) ?? const [])
        .map((e) => SubscriptionItem.fromJson(e as Json))
        .toList(),
    totalSenders: (j['totalSenders'] as num?)?.toInt() ?? 0,
    totalMessages: (j['totalMessages'] as num?)?.toInt() ?? 0,
  );
}

class SavedSearchView {
  const SavedSearchView({
    required this.id,
    required this.name,
    required this.query,
    this.icon = 'search',
    this.createdAt = 0,
  });

  final String id, name, query, icon;
  final int createdAt;

  factory SavedSearchView.fromJson(Json j) => SavedSearchView(
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? '',
    query: j['query'] as String? ?? '',
    icon: j['icon'] as String? ?? 'search',
    createdAt: (j['createdAt'] as num?)?.toInt() ?? 0,
  );
}
