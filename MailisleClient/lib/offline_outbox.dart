import 'models.dart';

enum OfflineOutboxStatus { queued, sending, needsConfirmation, failed }

class OfflineOutboxItem {
  const OfflineOutboxItem({
    required this.requestId,
    required this.accountId,
    required this.from,
    required this.to,
    this.cc = const [],
    this.bcc = const [],
    required this.subject,
    required this.bodyText,
    this.bodyHtml,
    this.inReplyTo,
    required this.createdAt,
    this.status = OfflineOutboxStatus.queued,
    this.lastError,
  });

  final String requestId;
  final String accountId;
  final String from;
  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final String bodyText;
  final String? bodyHtml;
  final String? inReplyTo;
  final int createdAt;
  final OfflineOutboxStatus status;
  final String? lastError;

  OfflineOutboxItem copyWith({
    OfflineOutboxStatus? status,
    String? lastError,
    bool clearError = false,
  }) => OfflineOutboxItem(
    requestId: requestId,
    accountId: accountId,
    from: from,
    to: to,
    cc: cc,
    bcc: bcc,
    subject: subject,
    bodyText: bodyText,
    bodyHtml: bodyHtml,
    inReplyTo: inReplyTo,
    createdAt: createdAt,
    status: status ?? this.status,
    lastError: clearError ? null : (lastError ?? this.lastError),
  );

  Json toSendPayload() => {
    'requestId': requestId,
    'accountId': accountId,
    'from': from,
    'to': to,
    'cc': cc,
    'bcc': bcc,
    'subject': subject,
    'bodyText': bodyText,
    if (bodyHtml != null && bodyHtml!.trim().isNotEmpty) 'bodyHtml': bodyHtml,
    if (inReplyTo != null && inReplyTo!.trim().isNotEmpty)
      'inReplyTo': inReplyTo,
  };

  Json toJson() => {
    ...toSendPayload(),
    'createdAt': createdAt,
    'status': status.name,
    if (lastError != null) 'lastError': lastError,
  };

  factory OfflineOutboxItem.fromJson(Json j) {
    final statusRaw = (j['status'] as String? ?? 'queued').trim();
    final parsedStatus = OfflineOutboxStatus.values.firstWhere(
      (v) => v.name == statusRaw,
      orElse: () => OfflineOutboxStatus.queued,
    );
    List<String> strList(Object? raw) =>
        raw is List ? raw.map((e) => e.toString()).toList() : const [];
    return OfflineOutboxItem(
      requestId: j['requestId'] as String? ?? '',
      accountId: j['accountId'] as String? ?? '',
      from: j['from'] as String? ?? '',
      to: strList(j['to']),
      cc: strList(j['cc']),
      bcc: strList(j['bcc']),
      subject: j['subject'] as String? ?? '',
      bodyText: j['bodyText'] as String? ?? '',
      bodyHtml: j['bodyHtml'] as String?,
      inReplyTo: j['inReplyTo'] as String?,
      createdAt: (j['createdAt'] as num?)?.toInt() ?? 0,
      status: parsedStatus,
      lastError: j['lastError'] as String?,
    );
  }
}
