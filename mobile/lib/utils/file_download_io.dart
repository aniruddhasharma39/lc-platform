import 'dart:io';
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';

Future<void> saveAndOpenFilePlatform({
  required List<int> bytes,
  required String filename,
  required String mimeType,
}) async {
  Directory dir;
  try {
    dir = await getTemporaryDirectory();
  } catch (_) {
    dir = await getApplicationDocumentsDirectory();
  }
  final file = File('${dir.path}/$filename');
  await file.writeAsBytes(bytes, flush: true);
  try {
    await OpenFilex.open(
      file.path,
      type: mimeType.isNotEmpty ? mimeType : null,
    );
  } catch (_) {}
}

