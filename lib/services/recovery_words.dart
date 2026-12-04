// Location: lib/services/recovery_words.dart

/// Recovery words (v1.8.8): the ONE recovery credential.
///
/// The user chooses 1-3 words at registration; the SAME words
/// reset the account password AND prove the Black Hole "Forgot
/// PIN". The old 12-word phrase is gone — it is never asked for,
/// never generated, never verified.
///
/// Normalisation (identical to the server's
/// `auth::normalize_recovery_words`, so a hash set on one side
/// always verifies on the other): lowercase, trim, collapse any
/// run of whitespace to a single space. The words themselves are
/// unchanged — only case and spacing are ignored, so "Apple
/// BANANA" and "apple banana" are the same words.
///
/// Every place that takes words — registration, forgot password,
/// Black Hole forgot PIN, Settings — uses these two functions,
/// so all four accept exactly the same input.
library;

/// Lowercase + trim + collapse whitespace to single spaces.
String normalizeRecoveryWords(String input) {
  return input
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((w) => w.isNotEmpty)
      .join(' ');
}

/// Null when the words are valid, otherwise a plain message for
/// the screen to show. Rules: 1-3 words, 3-64 chars joined.
String? validateRecoveryWords(String input) {
  final words = normalizeRecoveryWords(input);
  if (words.isEmpty) return 'Enter 1 to 3 recovery words.';
  if (words.split(' ').length > 3) return 'At most 3 recovery words.';
  if (words.length < 3) {
    return 'Recovery words must be at least 3 characters.';
  }
  if (words.length > 64) {
    return 'Recovery words must be at most 64 characters.';
  }
  return null;
}
