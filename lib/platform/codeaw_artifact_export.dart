import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

/// A user-picked export destination, not Tako's model-readable workspace.
Future<bool> saveCodeawArtifact(String name, Uint8List bytes) async =>
    await FilePicker.saveFile(fileName: name, bytes: bytes) != null;
