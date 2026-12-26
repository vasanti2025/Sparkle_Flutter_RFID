/// TLS / certificate failures from Dart HttpClient and Dio.
/// Display-only helpers — does not disable certificate checks.
class TlsError {
  static const clockMessage =
      'Secure connection failed. Turn on automatic Date & Time on the device, then try again.';
  static const handshakeMessage =
      'Secure connection failed. Check internet and try again.';

  static bool isTls(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('handshake') ||
        text.contains('certificate_verify_failed') ||
        text.contains('certificate is not yet valid') ||
        text.contains('certificate has expired') ||
        text.contains('certificate_verify') ||
        text.contains('handshakeexception') ||
        text.contains('certificateverifyfailed');
  }

  static bool isClockSkew(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('certificate is not yet valid') ||
        text.contains('certificate has expired') ||
        text.contains('certificate_not_yet_valid');
  }

  static bool isRetryable(Object error) => isTls(error);

  static String friendly(Object error) {
    if (isClockSkew(error)) return clockMessage;
    if (isTls(error)) return handshakeMessage;
    return error.toString().replaceFirst('Exception: ', '');
  }

  static String friendlyMessage(String? message, {String? fallback}) {
    if (message == null || message.trim().isEmpty) return fallback ?? '';
    if (isTls(message)) return friendly(message);
    return message;
  }
}
