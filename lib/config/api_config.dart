/// Live API config — ONE place to change the server URL.
///
/// Live server (Render, free tier): https://buraq-server-mnj7.onrender.com
/// Local testing:
///   Android emulator: http://10.0.2.2:3000
///   Real phone on the same Wi-Fi: http://<your-PC-IP>:3000
///   This PC / web: http://localhost:3000
///
/// Render free sleeps after ~15 min idle — the first request after a
/// sleep can take ~50 s to wake the server. ApiClient uses a long
/// timeout and reports that as "server waking up" instead of failing.
class ApiConfig {
  static const String baseUrl = 'https://buraq-server-mnj7.onrender.com';

  /// wss://buraq-server-mnj7.onrender.com/ws?token=...
  static String get wsBaseUrl {
    if (baseUrl.startsWith('https://')) {
      return baseUrl.replaceFirst('https://', 'wss://');
    }
    if (baseUrl.startsWith('http://')) {
      return baseUrl.replaceFirst('http://', 'ws://');
    }
    return baseUrl;
  }

  static String wsUrl(String token) =>
      '$wsBaseUrl/ws?token=${Uri.encodeComponent(token)}';

  /// Long timeout: Render free needs up to ~50 s to wake from sleep.
  static const Duration longTimeout = Duration(seconds: 60);
  static const Duration shortTimeout = Duration(seconds: 20);
}
