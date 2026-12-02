import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker_writable/src/event_handling.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:synchronized/synchronized.dart';

final _logger = Logger('file_picker_writable');

/// Contains information about a user selected file.
class FileInfo {
  FileInfo({
    required this.identifier,
    required this.persistable,
    required this.uri,
    this.fileName,
  });

  static FileInfo fromJson(Map<String, dynamic> json) => FileInfo(
        identifier: json['identifier'] as String,
        persistable: (json['persistable'] as String?) == 'true',
        uri: json['uri'] as String,
        fileName: json['fileName'] as String?,
      );

  static FileInfo fromJsonString(String jsonString) =>
      fromJson(json.decode(jsonString) as Map<String, dynamic>);

  /// Identifier which can be used for reading at a later time, or used for
  /// writing back data. See [persistable] for details on the valid lifetime of
  /// the identifier.
  final String identifier;

  /// Indicates whether [identifier] is persistable. When true, it is safe to
  /// retain this identifier for access at any later time.
  ///
  /// When false, you cannot assume that access will be granted in the
  /// future. In particular, for files received from outside the app, the
  /// identifier may only be valid until the [FileOpenHandler] returns.
  final bool persistable;

  /// Platform dependent URI.
  /// - On android either content:// or file:// url.
  /// - On iOS a file:// URL below a document provider (like iCloud).
  ///   Not a really user friendly name.
  final String uri;

  /// If available, contains the file name of the original file.
  /// (ie. most of the time the last path segment). Especially useful
  /// with android content providers which typically do not contain
  /// an actual file name in the content uri.
  ///
  /// Might be null.
  final String? fileName;

  @override
  String toString() {
    return 'FileInfo{${toJson()}}';
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'identifier': identifier,
        'persistable': persistable.toString(),
        'uri': uri,
        'fileName': fileName,
      };

  /// Serializes this data into a json string for easy serialization.
  /// Can be read back using [fromJsonString].
  String toJsonString() => json.encode(toJson());
}

/// Contains information about a user selected directory and its top-level
/// files.
class DirectoryInfo {
  DirectoryInfo({
    required this.name,
    required this.uri,
    required this.identifier,
    required this.files,
  });

  static DirectoryInfo fromJson(Map<String, dynamic> json) {
    final rawFiles = json['files'] as List<dynamic>;
    return DirectoryInfo(
      name: json['name'] as String,
      uri: json['uri'] as String,
      identifier: json['identifier'] as String,
      files: rawFiles
          .map(
            (dynamic item) => FileInfo.fromJson(
              Map<String, dynamic>.from(item as Map<dynamic, dynamic>),
            ),
          )
          .toList(),
    );
  }

  static DirectoryInfo fromJsonString(String jsonString) =>
      fromJson(json.decode(jsonString) as Map<String, dynamic>);

  /// Display name of the selected directory.
  final String name;

  /// Platform dependent URI for the directory.
  final String uri;

  /// Identifier representing the selected directory.
  final String identifier;

  /// Top-level files contained in the selected directory.
  final List<FileInfo> files;

  @override
  String toString() => 'DirectoryInfo{${toJson()}}';

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'uri': uri,
        'identifier': identifier,
        'files': files.map((file) => file.toJson()).toList(),
      };

  /// Serializes this data into a json string for easy serialization.
  /// Can be read back using [fromJsonString].
  String toJsonString() => json.encode(toJson());
}

/// Contains either a user selected [FileInfo] or a user selected
/// [DirectoryInfo] returned from [FilePickerWritable.openFileOrDirectory].
class PickedFileOrDirectory {
  const PickedFileOrDirectory.file(FileInfo this.file) : directory = null;

  const PickedFileOrDirectory.directory(DirectoryInfo this.directory)
      : file = null;

  final FileInfo? file;
  final DirectoryInfo? directory;

  bool get isDirectory => directory != null;
  bool get isFile => file != null;

  static PickedFileOrDirectory fromJson(Map<String, dynamic> json) {
    final type = json['type'];
    if (type == 'file') {
      final rawFile = json['file'];
      if (rawFile is! Map<dynamic, dynamic>) {
        throw const FormatException(
          'Expected a map in "file" for PickedFileOrDirectory of type "file".',
        );
      }
      return PickedFileOrDirectory.file(
        FileInfo.fromJson(Map<String, dynamic>.from(rawFile)),
      );
    }
    if (type == 'directory') {
      final rawDirectory = json['directory'];
      if (rawDirectory is! Map<dynamic, dynamic>) {
        throw const FormatException(
          'Expected a map in "directory" for PickedFileOrDirectory of type "directory".',
        );
      }
      return PickedFileOrDirectory.directory(
        DirectoryInfo.fromJson(Map<String, dynamic>.from(rawDirectory)),
      );
    }
    throw FormatException('Unknown PickedFileOrDirectory type: $type');
  }

  Map<String, dynamic> toJson() {
    final dir = directory;
    if (dir != null) {
      return <String, dynamic>{
        'type': 'directory',
        'directory': dir.toJson(),
      };
    }
    return <String, dynamic>{
      'type': 'file',
      'file': file!.toJson(),
    };
  }

  @override
  String toString() => 'PickedFileOrDirectory{${toJson()}}';
}

typedef FileReader<T> = Future<T> Function(FileInfo fileInfo, File file);

/// Singleton to accessing services of the FilePickerWritable plugin.
///
/// It can be used for:
///
/// * Open a file picker to let the user pick an existing
///   file: [openFile]
/// * Open a directory picker to let the user pick a directory and list its
///   top-level files: [openDirectory]
/// * Open a file picker to let the user pick a location for creating
///   a new file: [openFileForCreate]
/// * Write a previously picked file [writeFileWithIdentifier]
/// * (re)read a previously picked file [readFile]
///
class FilePickerWritable {
  factory FilePickerWritable() => _instance;

  FilePickerWritable._() {
    _channel.setMethodCallHandler((call) async {
      _logger.fine('Got method call: {$call}');
      try {
        if (call.method == 'openFile') {
          final result =
              (call.arguments as Map<dynamic, dynamic>).cast<String, String>();
          final fileInfo = _resultToFileInfo(result);
          final file = _resultToFile(result);
          await _filePickerState._fireFileOpenHandlers(fileInfo, file);
          return true;
        } else if (call.method == 'handleUri') {
          await _filePickerState
              ._fireUriHandlers(Uri.parse(call.arguments as String));
          return true;
        } else if (call.method == 'handleError') {
          await _filePickerState._fireErrorEvent(
              ErrorEvent.fromJson(call.arguments as Map<dynamic, dynamic>));
        } else {
          throw PlatformException(
              code: 'MethodNotImplemented',
              message: 'method ${call.method} not implemented.');
        }
      } catch (e, stackTrace) {
        _logger.fine('Error while handling method call.', e, stackTrace);
        rethrow;
      }
    });
    _eventChannel.receiveBroadcastStream().listen((dynamic eventArg) {
      final event = (eventArg as Map<dynamic, dynamic>).cast<String, String>();
      if (event['type'] == 'log') {
        final exception = event['exception'] ?? '';
        _logger.fine('Native Log: ${event['level']}: ${event['message']} '
            '${exception == '' ? '' : ' Exception: $exception'}');
      }
    });
  }

  static const MethodChannel _channel =
      MethodChannel('design.codeux.file_picker_writable');
  static const EventChannel _eventChannel =
      EventChannel('design.codeux.file_picker_writable/events');
  static final FilePickerWritable _instance = FilePickerWritable._();

  final _filePickerState = FilePickerState();

  FilePickerState init() {
    _channel.invokeMethod<void>('init');
    return _filePickerState;
  }

  @Deprecated('use [openFile] instead.')
  Future<FileInfo?> openFilePicker() async {
    _logger.finest('openFilePicker()');
    final result =
        await _channel.invokeMapMethod<String, String>('openFilePicker');
    if (result == null) {
      // User cancelled.
      _logger.finer('User cancelled file picker.');
      return null;
    }
    return _resultToFileInfo(result);
  }

  /// Use [openFileForCreate] instead.
  @Deprecated('Use [openFileForCreate] instead.')
  Future<FileInfo?> openFilePickerForCreate(File file) async {
    _logger.finest('openFilePickerForCreate($file)');
    final result = await _channel.invokeMapMethod<String, String>(
        'openFilePickerForCreate', {'path': file.absolute.path});
    if (result == null) {
      // User cancelled.
      _logger.finer('User cancelled file picker.');
      return null;
    }
    return _resultToFileInfo(result);
  }

  /// Shows a file picker so the user can select a file and calls [reader]
  /// afterwards.
  ///
  /// [file] will point to a URI and standard
  /// File operations will fail. Use [fileInfo.uri] instead.
  Future<T?> openFile<T>(
      {String allowedExtensions = '*', required FileReader<T> reader}) async {
    _logger.finest('openFilePicker()');
    final result = await _channel.invokeMapMethod<String, String>(
        'openFilePicker', {'allowedExtensions': allowedExtensions});
    if (result == null) {
      // User cancelled.
      _logger.finer('User cancelled file picker.');
      return null;
    }
    final fileInfo = _resultToFileInfo(result);
    final file = _resultToFile(result);
    try {
      return await reader(fileInfo, file);
    } finally {
      // With no-copy, file is just a pointer to URI, delete is not relevant or safe if it were a real file.
      // But since it's constructed from URI string, file.delete() on it would separate from SAF.
      // Ideally we don't call delete() on it.
      if (Platform.isAndroid) {
        // file.delete() on a URI path often fails or is meaningless.
        // We'll suppressing it for now as part of cleanup.
      }

      unawaited(closeFile(identifier: fileInfo.identifier));
    }
  }

  /// Shows a directory picker so the user can select a folder and returns a
  /// [DirectoryInfo] containing the directory metadata and its top-level files,
  /// or `null` if the user cancelled the picker.
  Future<DirectoryInfo?> openDirectory() async {
    _logger.finest('openDirectory()');
    final result = await _channel
        .invokeMethod<Map<Object?, Object?>>('openDirectoryPicker');
    if (result == null) {
      _logger.finer('User cancelled directory picker.');
      return null;
    }
    return DirectoryInfo.fromJson(Map<String, dynamic>.from(result));
  }

  /// Shows a unified picker so the user can select either a file or a folder,
  /// returning a [PickedFileOrDirectory], or `null` if the user cancelled.
  Future<PickedFileOrDirectory?> openFileOrDirectory() async {
    _logger.finest('openFileOrDirectory()');
    final result = await _channel
        .invokeMethod<Map<Object?, Object?>>('openFileOrDirectoryPicker');
    if (result == null) {
      _logger.finer('User cancelled unified picker.');
      return null;
    }
    return PickedFileOrDirectory.fromJson(Map<String, dynamic>.from(result));
  }

  /// Opens a file picker for the user to create a file.
  /// It suggests an [fileName] file name and creates a file with the
  /// contents written to the temp file by [writer].
  ///
  /// Will return a [FileInfo] which allows future access to the file or
  /// `null` if the user cancelled the file picker.
  Future<FileInfo?> openFileForCreate({
    required String fileName,
    required Future<void> Function(File tempFile) writer,
  }) async {
    _logger.finest('openFilePickerForCreate($fileName)');
    return _createFileInNewTempDirectory(fileName, (tempFile) async {
      await writer(tempFile);
      final result = await _channel.invokeMapMethod<String, String>(
          'openFilePickerForCreate', {'path': tempFile.absolute.path});
      if (result == null) {
        // User cancelled.
        _logger.finer('User cancelled file picker.');
        return null;
      }
      return _resultToFileInfo(result);
    });
  }

  /// Reads the file previously picked by the user.
  /// Expects a [FileInfo.identifier] string for [identifier].
  ///
  /// On iOS and macOS a failure is a [PlatformException] whose `code` names
  /// the reason: `FileNotFound`, `PermissionDenied`, `BookmarkInvalid`,
  /// `FileNotDownloaded`, `ICLOUD_DOWNLOAD_FAILED`, `ICLOUD_DOWNLOAD_TIMEOUT`,
  /// `ProviderUnavailable`, `FILE_READ_FAILED`, or `UnknownError`. Its
  /// `details` map holds `stage`, `domain`, `code`, `underlyingDomain`,
  /// `underlyingCode`, `isStale`, `startAccessing`, `fileName` (last path
  /// component only) and `downloadingStatus` where known.
  ///
  Future<T> readFile<T>({
    required String identifier,
    required FileReader<T> reader,
  }) async {
    _logger.finest('readFile()');
    final result = await _channel.invokeMapMethod<String, String>(
        'readFileWithIdentifier', {'identifier': identifier});
    if (result == null) {
      throw StateError('Error while reading file with identifier $identifier');
    }
    final fileInfo = _resultToFileInfo(result);
    final file = _resultToFile(result);
    try {
      return await reader(fileInfo, file);
    } catch (e, stackTrace) {
      _logger.warning('Error while calling reader method.', e, stackTrace);
      rethrow;
    } finally {
      // Same as openFile, no temp file to delete.
      unawaited(closeFile(identifier: fileInfo.identifier));
    }
  }

  /// Closes the file previously picked by the user.
  /// Expects a [FileInfo.identifier] string for [identifier].
  ///
  Future<void> closeFile({
    required String identifier,
  }) async {
    _logger.finest('closeFile()');
    final result = await _channel.invokeMapMethod<String, String>(
        'closeFileWithIdentifier', {'identifier': identifier});
    if (result == null) {
      throw StateError('Error while closing file with identifier $identifier');
    }
  }

  /// Writes the file previously picked by the user.
  /// Expects a [FileInfo.identifier] string for [identifier].
  Future<FileInfo> writeFileWithIdentifier(String identifier, File file) async {
    _logger.finest('writeFileWithIdentifier(file: $file)');
    final result = await _channel
        .invokeMapMethod<String, String>('writeFileWithIdentifier', {
      'identifier': identifier,
      'path': file.absolute.path,
    });
    if (result == null) {
      throw StateError('Got null response for writeFileWithIdentifier');
    }
    return _resultToFileInfo(result);
  }

  /// Writes data to a file previously picked by the user.
  /// Expects a [FileInfo.identifier] string for [identifier].
  /// The [writer] will receive a file in a temporary directory named
  /// [fileName] (if not given will be called `temp`).
  /// The temporary directory will be deleted when writing is complete.
  Future<FileInfo> writeFile({
    required String identifier,
    String fileName = 'temp',
    required Future<void> Function(File file) writer,
  }) async {
    _logger.finest('writeFileWithIdentifier()');
    final result =
        await _createFileInNewTempDirectory(fileName, (tempFile) async {
      await writer(tempFile);
      final result = await _channel
          .invokeMapMethod<String, String>('writeFileWithIdentifier', {
        'identifier': identifier,
        'path': tempFile.absolute.path,
      });
      return result!;
    });
    return _resultToFileInfo(result);
  }

  /// Dispose of a persistable identifier, removing it from your app's list of
  /// accessible files. Afterwards, you will need the user to re-pick the file
  /// in order to access it again.
  ///
  /// Some platforms (Android) limit how many identifiers your app can persist
  /// at once. Use this method to remove identifiers you no longer need.
  Future<void> disposeIdentifier(String identifier) async {
    _logger.finest('disposeIdentifier()');
    return _channel
        .invokeMethod<void>('disposeIdentifier', {'identifier': identifier});
  }

  /// Dispose of all identifiers persisted for your app. Afterwards, you will
  /// need the user to re-pick any files in order to access them.
  ///
  /// Some platforms (Android) limit how many identifiers your app can persist
  /// at once. Use this method to ensure that all identifiers are disposed, even
  /// in the case where e.g. you have lost track of an identifier and so cannot
  /// call [disposeIdentifier] on it.
  Future<void> disposeAllIdentifiers() async {
    _logger.finest('disposeAllIdentifiers()');
    return _channel.invokeMethod<void>('disposeAllIdentifiers');
  }

  FileInfo _resultToFileInfo(Map<String, String> result) {
    return FileInfo(
      identifier: result['identifier']!,
      persistable: result['persistable'] == 'true',
      uri: result['uri']!,
      fileName: result['fileName'],
    );
  }

  File _resultToFile(Map<String, String> result) {
    return File(result['path']!);
  }

  Future<T> _createFileInNewTempDirectory<T>(
      String baseName, Future<T> Function(File tempFile) callback) async {
    if (baseName.length > 30) {
      baseName = baseName.substring(0, 30);
    }
    final tempDirBase = await getTemporaryDirectory();

    final tempDir = await tempDirBase.createTemp('file_picker_writable');
    await tempDir.create(recursive: true);
    final tempFile = File(path.join(
      tempDir.path,
      baseName,
    ));
    try {
      return await callback(tempFile);
    } finally {
      unawaited((() async {
        try {
          await tempDir.delete(recursive: true);
        } catch (error, stackTrace) {
          _logger.warning('Error while deleting temp dir.', error, stackTrace);
        }
      })());
    }
  }
}

/// State of the [FilePickerWritable] plugin to add listeners for events
/// like file opening and error handling.
class FilePickerState {
  final List<FilePickerEventHandler> _eventHandlers = [];
  FilePickerEvent? _pendingEvent;

//  void init() {
//    FilePickerWritable().init(openFileHandler: (fileInfo) {
//      _fireFileInfoHandlers(fileInfo);
//    }, uriHandler: (uri) {
//      _fireUriHandlers(uri);
//    });
//  }

  Future<bool> _fireFileOpenHandlers(FileInfo fileInfo, File file) async {
    return await _fireEvent(FilePickerEventOpen(fileInfo, file));
  }

  Future<bool> _fireErrorEvent(ErrorEvent errorEvent) async {
    _logger.fine('Firing error event for $errorEvent');
    return await _fireEvent(
      FilePickerEventLambda(
          (handler) => handler.handleErrorEvent(errorEvent), () async {},
          debugMessage: 'error: $errorEvent'),
    );
  }

  Future<bool> _fireEvent(FilePickerEvent event) async {
    try {
      for (final handler in _eventHandlers) {
        if (await event.dispatch(handler)) {
          unawaited(event.dispose());
          return true;
        }
      }
      if (_pendingEvent != null) {
        unawaited(_pendingEvent?.dispose());
      }
      _pendingEvent = event;
      return false;
    } catch (e, stackTrace) {
      _logger.severe('Error while dispatching ${event.debugMessage} event.', e,
          stackTrace);
      rethrow;
    }
  }

  final _pendingEventLock = Lock();

  void _registerFilePickerEventHandler(FilePickerEventHandler handler) {
    if (_pendingEvent != null) {
      _pendingEventLock.synchronized(() async {
        if (_pendingEvent != null) {
          if (await _pendingEvent!.dispatch(handler)) {
            _pendingEvent = null;
          }
        }
      });
    }
    _eventHandlers.add(handler);
  }

  /// deprecated: use [registerFileOpenHandler] instead.
  @Deprecated('use [registerFileOpenHandler] instead.')
  void registerFileInfoHandler(FileInfoHandler fileInfoHandler) {
    _registerFilePickerEventHandler(
        FilePickerEventHandlerLambda(fileInfoHandler: fileInfoHandler));
  }

  @Deprecated('use [removeFileOpenHandler] instead.')
  bool removeFileInfoHandler(FileInfoHandler fileInfoHandler) => _eventHandlers
      .remove(FilePickerEventHandlerLambda(fileInfoHandler: fileInfoHandler));

  /// Registers the [fileOpenHandler] to be called when the app is launched
  /// with a file it should open.
  /// The file object points at the user-selected resource and is not deleted
  /// when the handler returns.
  void registerFileOpenHandler(FileOpenHandler fileOpenHandler) =>
      _registerFilePickerEventHandler(
          FilePickerEventHandlerLambda(fileOpenHandler: fileOpenHandler));

  /// Removes the given [fileOpenHandler].
  bool removeFileOpenHandler(FileOpenHandler fileOpenHandler) => _eventHandlers
      .remove(FilePickerEventHandlerLambda(fileOpenHandler: fileOpenHandler));

  Future<bool> _fireUriHandlers(Uri uri) => _fireEvent(FilePickerEventLambda(
      (handler) => handler.handleUri(uri), () => null,
      debugMessage: 'handleUri($uri)'));

  void registerUriHandler(UriHandler uriHandler) =>
      _registerFilePickerEventHandler(
          FilePickerEventHandlerLambda(uriHandler: uriHandler));

  void removeUriHandler(UriHandler uriHandler) => _eventHandlers
      .remove(FilePickerEventHandlerLambda(uriHandler: uriHandler));

  /// Registers [errorEventHandler] which will be called when an error
  /// occurs during open handlers, when it can't be delivered otherwise.
  /// (ie. an error during initialisation of openURLs/File Open)
  void registerErrorEventHandler(ErrorEventHandler errorEventHandler) =>
      _registerFilePickerEventHandler(
          FilePickerEventHandlerLambda(errorEventHandler: errorEventHandler));

  void removeErrorEventHandler(ErrorEventHandler errorEventHandler) =>
      _eventHandlers.remove(
          FilePickerEventHandlerLambda(errorEventHandler: errorEventHandler));
}
