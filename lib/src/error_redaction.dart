/// Sanitizes the controller's outward diagnostics, not its error classifier.
/// Keep the origin host and surrounding native error codes; paths can contain
/// loopback capabilities, and any query parameter may be a signed credential.
String redactVideoError(
  String message, {
  required String sourceUrl,
  Map<String, String>? headers,
}) {
  var result = message.replaceAllMapped(_urls, (match) {
    final uri = Uri.tryParse(match[0]!.replaceAll(r'\/', '/'));
    if (uri == null || uri.host.isEmpty) return '[redacted URL]';
    return '${Uri(scheme: uri.scheme, host: uri.host, port: uri.hasPort ? uri.port : null)}/[redacted]';
  });
  result = result.replaceAllMapped(
    _headerFields,
    (match) => '${match[1]}[redacted]',
  );
  final secrets = <String>{};
  for (final entry in (headers ?? const <String, String>{}).entries) {
    if (!_sensitiveName.hasMatch(entry.key)) continue;
    secrets.add(entry.value);
    if (entry.key.toLowerCase().contains('authorization')) {
      secrets.add(entry.value.replaceFirst(RegExp(r'^\S+\s+'), ''));
    }
    if (entry.key.toLowerCase().contains('cookie')) {
      for (final cookie in entry.value.split(';')) {
        final split = cookie.indexOf('=');
        if (split >= 0) secrets.add(cookie.substring(split + 1).trim());
      }
    }
  }
  try {
    final uri = Uri.tryParse(sourceUrl);
    for (final entry
        in (uri?.queryParametersAll ?? const <String, List<String>>{})
            .entries) {
      if (_sensitiveName.hasMatch(entry.key)) secrets.addAll(entry.value);
    }
  } on FormatException {
    // Even a malformed source must retain safe, readable error reporting.
  }
  // Replace longest values first so overlapping credentials leave no suffix.
  final ordered = secrets.where((s) => s.isNotEmpty).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final secret in ordered) {
    result = result.replaceAll(secret, '[redacted]');
    result = result.replaceAll(Uri.encodeComponent(secret), '[redacted]');
  }
  return result;
}

final _urls = RegExp(
  r'''https?:(?://|\\/\\/)[^\s<>"']+''',
  caseSensitive: false,
);
final _sensitiveName = RegExp(
  r'auth|cookie|key|token|secret|sign|credential|password|policy',
  caseSensitive: false,
);
final _headerFields = RegExp(
  r'''(["']?(?:authorization|proxy-authorization|cookie|set-cookie|x-api-key|x-auth-token)["']?\s*[:=]\s*)[^\r\n]*''',
  caseSensitive: false,
);
