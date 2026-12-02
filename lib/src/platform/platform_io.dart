import 'dart:io';

/// Whether this runs on Android.
bool get isAndroid => Platform.isAndroid;

/// `<root>/winche/<key>`, this server's folder for a user: the user's folder from before 1.2.0 (`<root>/winche/<oldKey>`,
/// unmarked) renamed to it if it isn't there yet, and marked with [scope] (a `.scope` file). A folder marked with
/// another server is never taken. Without a [scope] (no address), the folder is the old one, as before.
Future<String> adoptStorageFolder(String root, String key, String oldKey, String? scope) async {
  final folder = Directory('$root/winche/$key');
  if (scope == null) return folder.path;
  if (key != oldKey && !await folder.exists()) {
    final old = Directory('$root/winche/$oldKey');
    if (await old.exists() && !await File('${old.path}/.scope').exists()) {
      try {
        await old.rename(folder.path);
      } on FileSystemException {
        // Taken meanwhile (another isolate or process): start from whatever is there.
      }
    }
  }
  await folder.create(recursive: true);
  final marker = File('${folder.path}/.scope');
  if (!await marker.exists()) await marker.writeAsString(scope);
  return folder.path;
}
