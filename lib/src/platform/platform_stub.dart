/// Whether this runs on Android (never, here: no `dart:io`).
bool get isAndroid => false;

/// `<root>/winche/<key>` (no files here to adopt or mark).
Future<String> adoptStorageFolder(String root, String key, String oldKey, String? scope) async => '$root/winche/$key';
