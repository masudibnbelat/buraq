// Location: lib/utils/links.dart
/// URL detection, shared by the chat bubble linkifier (v1.6.20)
/// and the Media & Files links tab (v1.6.23) — one regex, one
/// stripping rule, so a link the chat treats as a link is a link
/// in the files list too.
///
/// URLs: http(s) links and bare www. links. Trailing punctuation
/// (.,;:!? and unmatched closers) belongs to the sentence, not
/// the link.
final urlRegex = RegExp(
  r'(https?://[^\s<>]+|www\.[^\s<>]+)',
  caseSensitive: false,
);

/// The URLs inside [text], cleaned of trailing punctuation /
/// unmatched closers (same rule as the chat linkifier).
List<String> extractUrls(String text) {
  final out = <String>[];
  for (final match in urlRegex.allMatches(text)) {
    var url = match.group(0)!;
    while (url.isNotEmpty && '.,;:!?'.contains(url[url.length - 1])) {
      url = url.substring(0, url.length - 1);
    }
    while (url.endsWith(')') || url.endsWith(']')) {
      final open = url.endsWith(')') ? '(' : '[';
      if (!url.contains(open)) {
        url = url.substring(0, url.length - 1);
      } else {
        break;
      }
    }
    if (url.isNotEmpty) out.add(url);
  }
  return out;
}

/// True when [text] contains at least one URL.
bool messageHasLink(String text) => urlRegex.hasMatch(text);

/// Add a scheme to a bare www. link so it can be launched.
String normalizeUrl(String rawUrl) {
  final url = rawUrl.trim();
  if (url.toLowerCase().startsWith('http')) return url;
  return 'https://$url';
}
