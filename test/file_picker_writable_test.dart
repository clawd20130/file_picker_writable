import 'dart:async';
import 'dart:io';

import 'package:file_picker_writable/file_picker_writable.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _methodChannel = 'design.codeux.file_picker_writable';
const _eventChannel = 'design.codeux.file_picker_writable/events';
const _pathProviderChannel = 'plugins.flutter.io/path_provider';
const _codec = StandardMethodCodec();

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  setUpAll(() {
    messenger.setMockMessageHandler(
      _eventChannel,
      (message) async => _codec.encodeSuccessEnvelope(null),
    );
    // Initialize the singleton after the event channel has a test handler.
    FilePickerWritable();
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(
      const MethodChannel(_methodChannel),
      null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel(_pathProviderChannel),
      null,
    );
  });

  test('external open handlers never delete the selected file', () async {
    final directory = await Directory.systemTemp.createTemp('picker-event-');
    addTearDown(() => directory.delete(recursive: true));
    final selectedFile = File('${directory.path}/selected.txt');
    await selectedFile.writeAsString('keep me');

    String? openedContent;
    Future<bool> handler(FileInfo info, File file) async {
      openedContent = await file.readAsString();
      return true;
    }

    messenger.setMockMethodCallHandler(
      const MethodChannel(_methodChannel),
      (call) async => null,
    );
    final state = FilePickerWritable().init();
    state.registerFileOpenHandler(handler);
    addTearDown(() => state.removeFileOpenHandler(handler));

    final response = Completer<ByteData?>();
    await messenger.handlePlatformMessage(
      _methodChannel,
      _codec.encodeMethodCall(
        MethodCall('openFile', <String, String>{
          'path': selectedFile.path,
          'identifier': 'bookmark',
          'persistable': 'true',
          'uri': selectedFile.uri.toString(),
          'fileName': 'selected.txt',
        }),
      ),
      response.complete,
    );
    _codec.decodeEnvelope((await response.future)!);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(openedContent, 'keep me');
    expect(await selectedFile.exists(), isTrue);
    expect(await selectedFile.readAsString(), 'keep me');
  });

  test('openFile passes picker options and reads the returned file', () async {
    final directory = await Directory.systemTemp.createTemp('picker-open-');
    addTearDown(() => directory.delete(recursive: true));
    final selectedFile = File('${directory.path}/selected.srt');
    await selectedFile.writeAsString('subtitle');
    final calls = <MethodCall>[];

    messenger.setMockMethodCallHandler(const MethodChannel(_methodChannel), (
      call,
    ) async {
      calls.add(call);
      if (call.method == 'openFilePicker') {
        return <String, String>{
          'path': selectedFile.path,
          'identifier': 'bookmark',
          'persistable': 'true',
          'uri': selectedFile.uri.toString(),
          'fileName': 'selected.srt',
        };
      }
      if (call.method == 'closeFileWithIdentifier') {
        return <String, String>{
          'path': selectedFile.path,
          'identifier': 'bookmark',
          'persistable': 'true',
          'uri': selectedFile.uri.toString(),
          'fileName': 'selected.srt',
        };
      }
      return null;
    });

    final content = await FilePickerWritable().openFile<String>(
      allowedExtensions: 'srt,vtt',
      reader: (info, file) => file.readAsString(),
    );
    await Future<void>.delayed(Duration.zero);

    expect(content, 'subtitle');
    expect(calls.first.method, 'openFilePicker');
    expect(calls.first.arguments, <String, String>{
      'allowedExtensions': 'srt,vtt',
    });
    expect(
      calls.any((call) => call.method == 'closeFileWithIdentifier'),
      isTrue,
    );
  });

  test(
    'openFileForCreate writes the proposed file before native save',
    () async {
      String? stagedContent;
      messenger.setMockMethodCallHandler(
        const MethodChannel(_pathProviderChannel),
        (call) async => Directory.systemTemp.path,
      );
      messenger.setMockMethodCallHandler(const MethodChannel(_methodChannel), (
        call,
      ) async {
        if (call.method != 'openFilePickerForCreate') {
          return null;
        }
        final arguments = (call.arguments as Map<Object?, Object?>)
            .cast<String, Object?>();
        final stagedFile = File(arguments['path']! as String);
        stagedContent = await stagedFile.readAsString();
        return <String, String>{
          'path': stagedFile.path,
          'identifier': 'created-bookmark',
          'persistable': 'true',
          'uri': Uri.file('/tmp/created.codeux').toString(),
          'fileName': 'created.codeux',
        };
      });

      final result = await FilePickerWritable().openFileForCreate(
        fileName: 'created.codeux',
        writer: (file) => file.writeAsString('new content'),
      );

      expect(stagedContent, 'new content');
      expect(result?.fileName, 'created.codeux');
    },
  );

  test(
    'picker cancellation returns null without invoking the reader',
    () async {
      messenger.setMockMethodCallHandler(
        const MethodChannel(_methodChannel),
        (call) async => null,
      );

      var readerCalled = false;
      final result = await FilePickerWritable().openFile<String>(
        reader: (info, file) async {
          readerCalled = true;
          return 'unexpected';
        },
      );

      expect(result, isNull);
      expect(readerCalled, isFalse);
    },
  );

  test('readFile surfaces the native read error reason and details', () async {
    messenger.setMockMethodCallHandler(const MethodChannel(_methodChannel), (
      call,
    ) async {
      throw PlatformException(
        code: 'FileNotFound',
        message: 'The file clip.MOV could not be opened.',
        details: <String, Object>{
          'stage': 'read',
          'domain': 'NSCocoaErrorDomain',
          'code': 260,
          'isStale': false,
          'startAccessing': true,
          'fileName': 'clip.MOV',
        },
      );
    });

    final error = await FilePickerWritable()
        .readFile<void>(identifier: 'bookmark', reader: (info, file) async {})
        .then<Object?>((_) => null, onError: (Object e) => e);

    expect(error, isA<PlatformException>());
    final exception = error! as PlatformException;
    expect(exception.code, 'FileNotFound');
    expect(exception.details, containsPair('code', 260));
    expect(exception.details, containsPair('fileName', 'clip.MOV'));
  });

  test('handleError events carry the reason code and details', () async {
    messenger.setMockMethodCallHandler(
      const MethodChannel(_methodChannel),
      (call) async => null,
    );
    final state = FilePickerWritable().init();
    final errors = <ErrorEvent>[];
    Future<bool> handler(ErrorEvent event) async {
      errors.add(event);
      return true;
    }

    state.registerErrorEventHandler(handler);
    addTearDown(() => state.removeErrorEventHandler(handler));

    final response = Completer<ByteData?>();
    await messenger.handlePlatformMessage(
      _methodChannel,
      _codec.encodeMethodCall(
        const MethodCall('handleError', <String, Object>{
          'message': 'Error while handling openUrl',
          'code': 'PermissionDenied',
          'details': <String, Object>{'code': 257, 'startAccessing': false},
        }),
      ),
      response.complete,
    );
    await response.future;

    expect(errors.single.code, 'PermissionDenied');
    expect(errors.single.details, containsPair('code', 257));
  });

  group('DirectoryInfo', () {
    test(
      'fromJson/toJson and fromJsonString/toJsonString round-trip with multiple files',
      () {
        final original = DirectoryInfo(
          name: 'Lectures',
          uri: 'file:///private/var/mobile/Containers/Shared/Lectures/',
          identifier: 'dir-bookmark-base64',
          files: <FileInfo>[
            FileInfo(
              identifier:
                  'fpw_dir_child_v1:eyJkaXJCb29rbWFyayI6IlptOXNaR1Z5IiwicmVsUGF0aCI6Imxlc3NvbjEubXAzIn0',
              persistable: true,
              uri:
                  'file:///private/var/mobile/Containers/Shared/Lectures/lesson1.mp3',
              fileName: 'lesson1.mp3',
            ),
            FileInfo(
              identifier:
                  'content://com.android.externalstorage.documents/tree/primary%3ALectures/document/primary%3ALectures%2Fnotes.txt',
              persistable: false,
              uri:
                  'content://com.android.externalstorage.documents/tree/primary%3ALectures/document/primary%3ALectures%2Fnotes.txt',
              fileName: null,
            ),
          ],
        );

        final fromMap = DirectoryInfo.fromJson(original.toJson());
        final fromString = DirectoryInfo.fromJsonString(
          original.toJsonString(),
        );

        for (final parsed in <DirectoryInfo>[fromMap, fromString]) {
          expect(parsed.name, 'Lectures');
          expect(parsed.uri, original.uri);
          expect(parsed.identifier, 'dir-bookmark-base64');
          expect(parsed.files, hasLength(2));

          expect(parsed.files[0].identifier, original.files[0].identifier);
          expect(parsed.files[0].persistable, isTrue);
          expect(parsed.files[0].uri, original.files[0].uri);
          expect(parsed.files[0].fileName, 'lesson1.mp3');

          expect(parsed.files[1].identifier, original.files[1].identifier);
          expect(parsed.files[1].persistable, isFalse);
          expect(parsed.files[1].uri, original.files[1].uri);
          expect(parsed.files[1].fileName, isNull);
        }
        expect(fromString.toString(), 'DirectoryInfo{${original.toJson()}}');
      },
    );

    test('round-trips empty files list', () {
      final empty = DirectoryInfo(
        name: 'EmptyFolder',
        uri:
            'content://com.android.externalstorage.documents/tree/primary%3AEmptyFolder',
        identifier:
            'content://com.android.externalstorage.documents/tree/primary%3AEmptyFolder',
        files: <FileInfo>[],
      );

      final fromMap = DirectoryInfo.fromJson(empty.toJson());
      final fromString = DirectoryInfo.fromJsonString(empty.toJsonString());

      for (final parsed in <DirectoryInfo>[fromMap, fromString]) {
        expect(parsed.name, 'EmptyFolder');
        expect(parsed.uri, empty.uri);
        expect(parsed.identifier, empty.identifier);
        expect(parsed.files, isEmpty);
      }
    });
  });

  group('openDirectory', () {
    test(
      'invokes openDirectoryPicker and parses DirectoryInfo and FileInfo entries',
      () async {
        final calls = <MethodCall>[];
        const iosChildId =
            'fpw_dir_child_v1:eyJkaXJCb29rbWFyayI6IlptOXNaR1Z5IiwicmVsUGF0aCI6ImVwaXNvZGUwMS5tNGEifQ';
        const androidChildId =
            'content://com.android.externalstorage.documents/tree/primary%3APodcasts/document/primary%3APodcasts%2Fepisode02.mp3';

        messenger.setMockMethodCallHandler(
          const MethodChannel(_methodChannel),
          (call) async {
            calls.add(call);
            if (call.method == 'openDirectoryPicker') {
              return <Object?, Object?>{
                'name': 'Podcasts',
                'uri': 'file:///var/mobile/Documents/Podcasts/',
                'identifier': 'Zm9sZGVy',
                'files': <Object?>[
                  <Object?, Object?>{
                    'identifier': iosChildId,
                    'persistable': 'true',
                    'uri':
                        'file:///var/mobile/Documents/Podcasts/episode01.m4a',
                    'fileName': 'episode01.m4a',
                  },
                  <Object?, Object?>{
                    'identifier': androidChildId,
                    'persistable': 'true',
                    'uri': androidChildId,
                    'fileName': 'episode02.mp3',
                  },
                ],
              };
            }
            return null;
          },
        );

        final result = await FilePickerWritable().openDirectory();

        expect(calls, hasLength(1));
        expect(calls.single.method, 'openDirectoryPicker');
        expect(calls.single.arguments, isNull);
        expect(result, isNotNull);
        expect(result!.name, 'Podcasts');
        expect(result.uri, 'file:///var/mobile/Documents/Podcasts/');
        expect(result.identifier, 'Zm9sZGVy');
        expect(result.files, hasLength(2));
        expect(result.files[0].identifier, iosChildId);
        expect(result.files[0].persistable, isTrue);
        expect(
          result.files[0].uri,
          'file:///var/mobile/Documents/Podcasts/episode01.m4a',
        );
        expect(result.files[0].fileName, 'episode01.m4a');
        expect(result.files[1].identifier, androidChildId);
        expect(result.files[1].persistable, isTrue);
        expect(result.files[1].uri, androidChildId);
        expect(result.files[1].fileName, 'episode02.mp3');
      },
    );

    test('handles an empty folder', () async {
      messenger.setMockMethodCallHandler(
        const MethodChannel(_methodChannel),
        (call) async {
          if (call.method == 'openDirectoryPicker') {
            return <Object?, Object?>{
              'name': 'Empty',
              'uri':
                  'content://com.android.externalstorage.documents/tree/primary%3AEmpty',
              'identifier':
                  'content://com.android.externalstorage.documents/tree/primary%3AEmpty',
              'files': <Object?>[],
            };
          }
          return null;
        },
      );

      final result = await FilePickerWritable().openDirectory();

      expect(result, isNotNull);
      expect(result!.name, 'Empty');
      expect(result.files, isEmpty);
    });

    test('returns null on user cancellation', () async {
      messenger.setMockMethodCallHandler(
        const MethodChannel(_methodChannel),
        (call) async => null,
      );

      final result = await FilePickerWritable().openDirectory();

      expect(result, isNull);
    });

    test('propagates PlatformException errors', () async {
      messenger.setMockMethodCallHandler(
        const MethodChannel(_methodChannel),
        (call) async {
          throw PlatformException(
            code: 'PermissionDenied',
            message: 'Unable to access selected directory.',
            details: <String, Object>{'stage': 'openDirectory'},
          );
        },
      );

      final error = await FilePickerWritable().openDirectory().then<Object?>(
            (_) => null,
            onError: (Object e) => e,
          );

      expect(error, isA<PlatformException>());
      final exception = error! as PlatformException;
      expect(exception.code, 'PermissionDenied');
      expect(exception.message, 'Unable to access selected directory.');
      expect(exception.details, containsPair('stage', 'openDirectory'));
    });
  });

  group('PickedFileOrDirectory', () {
    test('file constructor and fromJson/toJson round-trip', () {
      final info = FileInfo(
        identifier: 'file-bookmark',
        persistable: true,
        uri: 'file:///var/mobile/Documents/clip.mkv',
        fileName: 'clip.mkv',
      );
      final picked = PickedFileOrDirectory.file(info);

      expect(picked.isFile, isTrue);
      expect(picked.isDirectory, isFalse);
      expect(picked.file, same(info));
      expect(picked.directory, isNull);

      final json = picked.toJson();
      expect(json['type'], 'file');
      final parsed = PickedFileOrDirectory.fromJson(json);
      expect(parsed.isFile, isTrue);
      expect(parsed.isDirectory, isFalse);
      expect(parsed.file?.identifier, 'file-bookmark');
      expect(parsed.file?.persistable, isTrue);
      expect(parsed.file?.uri, 'file:///var/mobile/Documents/clip.mkv');
      expect(parsed.file?.fileName, 'clip.mkv');
      expect(parsed.directory, isNull);
      expect(parsed.toString(), 'PickedFileOrDirectory{$json}');
    });

    test('directory constructor and fromJson/toJson round-trip', () {
      final dir = DirectoryInfo(
        name: 'Lectures',
        uri: 'file:///var/mobile/Documents/Lectures/',
        identifier: 'dir-bookmark',
        files: <FileInfo>[
          FileInfo(
            identifier:
                'fpw_dir_child_v1:eyJkaXJCb29rbWFyayI6IlptOXNaR1Z5IiwicmVsUGF0aCI6IlZvbC4uMS5tcDMifQ',
            persistable: true,
            uri: 'file:///var/mobile/Documents/Lectures/Vol..1.mp3',
            fileName: 'Vol..1.mp3',
          ),
        ],
      );
      final picked = PickedFileOrDirectory.directory(dir);

      expect(picked.isDirectory, isTrue);
      expect(picked.isFile, isFalse);
      expect(picked.directory, same(dir));
      expect(picked.file, isNull);

      final json = picked.toJson();
      expect(json['type'], 'directory');
      final parsed = PickedFileOrDirectory.fromJson(json);
      expect(parsed.isDirectory, isTrue);
      expect(parsed.isFile, isFalse);
      expect(parsed.file, isNull);
      expect(parsed.directory?.name, 'Lectures');
      expect(parsed.directory?.identifier, 'dir-bookmark');
      expect(parsed.directory?.files, hasLength(1));
      expect(parsed.directory?.files.single.fileName, 'Vol..1.mp3');
      expect(parsed.toString(), 'PickedFileOrDirectory{$json}');
    });

    test('fromJson throws FormatException on invalid payloads', () {
      expect(
        () => PickedFileOrDirectory.fromJson(<String, dynamic>{}),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => PickedFileOrDirectory.fromJson(<String, dynamic>{
          'type': 'symlink',
        }),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => PickedFileOrDirectory.fromJson(<String, dynamic>{
          'type': 'file',
          'file': 'not-a-map',
        }),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => PickedFileOrDirectory.fromJson(<String, dynamic>{
          'type': 'directory',
          'directory': null,
        }),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('openFileOrDirectory', () {
    test('parses a picked file result', () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(
        const MethodChannel(_methodChannel),
        (call) async {
          calls.add(call);
          if (call.method == 'openFileOrDirectoryPicker') {
            return <Object?, Object?>{
              'type': 'file',
              'file': <Object?, Object?>{
                'identifier': 'file-bookmark-b64',
                'persistable': 'true',
                'uri': 'file:///var/mobile/Documents/episode.webm',
                'fileName': 'episode.webm',
              },
            };
          }
          return null;
        },
      );

      final result = await FilePickerWritable().openFileOrDirectory();

      expect(calls, hasLength(1));
      expect(calls.single.method, 'openFileOrDirectoryPicker');
      expect(calls.single.arguments, isNull);
      expect(result, isNotNull);
      expect(result!.isFile, isTrue);
      expect(result.isDirectory, isFalse);
      expect(result.directory, isNull);
      expect(result.file?.identifier, 'file-bookmark-b64');
      expect(result.file?.persistable, isTrue);
      expect(result.file?.uri, 'file:///var/mobile/Documents/episode.webm');
      expect(result.file?.fileName, 'episode.webm');
    });

    test('parses a picked directory result', () async {
      final calls = <MethodCall>[];
      const childId =
          'fpw_dir_child_v1:eyJkaXJCb29rbWFyayI6IlptOXNaR1Z5IiwicmVsUGF0aCI6Imxlc3NvbjEubXAzIn0';

      messenger.setMockMethodCallHandler(
        const MethodChannel(_methodChannel),
        (call) async {
          calls.add(call);
          if (call.method == 'openFileOrDirectoryPicker') {
            return <Object?, Object?>{
              'type': 'directory',
              'directory': <Object?, Object?>{
                'name': 'Season 1',
                'uri': 'file:///var/mobile/Documents/Season%201/',
                'identifier': 'Zm9sZGVy',
                'files': <Object?>[
                  <Object?, Object?>{
                    'identifier': childId,
                    'persistable': 'true',
                    'uri':
                        'file:///var/mobile/Documents/Season%201/lesson1.mp3',
                    'fileName': 'lesson1.mp3',
                  },
                ],
              },
            };
          }
          return null;
        },
      );

      final result = await FilePickerWritable().openFileOrDirectory();

      expect(calls.single.method, 'openFileOrDirectoryPicker');
      expect(calls.single.arguments, isNull);
      expect(result, isNotNull);
      expect(result!.isDirectory, isTrue);
      expect(result.isFile, isFalse);
      expect(result.file, isNull);
      expect(result.directory?.name, 'Season 1');
      expect(result.directory?.identifier, 'Zm9sZGVy');
      expect(result.directory?.files, hasLength(1));
      expect(result.directory?.files.single.identifier, childId);
      expect(result.directory?.files.single.fileName, 'lesson1.mp3');
    });

    test('returns null on user cancellation', () async {
      messenger.setMockMethodCallHandler(
        const MethodChannel(_methodChannel),
        (call) async => null,
      );

      final result = await FilePickerWritable().openFileOrDirectory();

      expect(result, isNull);
    });

    test('throws FormatException on malformed native payload', () async {
      messenger.setMockMethodCallHandler(
        const MethodChannel(_methodChannel),
        (call) async => <Object?, Object?>{
          'type': 'unexpected',
        },
      );

      await expectLater(
        FilePickerWritable().openFileOrDirectory(),
        throwsA(isA<FormatException>()),
      );
    });

    test('propagates PlatformException errors', () async {
      messenger.setMockMethodCallHandler(
        const MethodChannel(_methodChannel),
        (call) async {
          throw PlatformException(
            code: 'ErrorProcessingResult',
            message: 'Unable to read selection.',
            details: <String, Object>{'reason': 'PermissionDenied'},
          );
        },
      );

      final error =
          await FilePickerWritable().openFileOrDirectory().then<Object?>(
                (_) => null,
                onError: (Object e) => e,
              );

      expect(error, isA<PlatformException>());
      final exception = error! as PlatformException;
      expect(exception.code, 'ErrorProcessingResult');
      expect(exception.message, 'Unable to read selection.');
      expect(exception.details, containsPair('reason', 'PermissionDenied'));
    });
  });

  group('iCloud download error propagation', () {
    for (final entry in const <({String code, String? reason})>[
      (code: 'FileNotDownloaded', reason: 'failed'),
      (code: 'FileNotDownloaded', reason: 'timeout'),
      (code: 'UnknownError', reason: null),
    ]) {
      final label =
          entry.reason == null ? entry.code : '${entry.code} (${entry.reason})';
      test('readFile propagates $label with diagnostic details', () async {
        messenger.setMockMethodCallHandler(
          const MethodChannel(_methodChannel),
          (call) async {
            throw PlatformException(
              code: entry.code,
              message: 'Failed downloading 002.mp3 from iCloud',
              details: <String, Object>{
                'stage': 'read',
                'fileName': '002.mp3',
                'downloadingStatus':
                    'NSURLUbiquitousItemDownloadingStatusNotDownloaded',
                if (entry.reason != null) 'icloudDownloadError': entry.reason!,
              },
            );
          },
        );

        final error = await FilePickerWritable()
            .readFile<void>(
              identifier: 'fpw_dir_child_v1:abc',
              reader: (info, file) async {},
            )
            .then<Object?>((_) => null, onError: (Object e) => e);

        expect(error, isA<PlatformException>());
        final exception = error! as PlatformException;
        expect(exception.code, entry.code);
        expect(exception.details, containsPair('fileName', '002.mp3'));
        if (entry.reason != null) {
          expect(
            exception.details,
            containsPair('icloudDownloadError', entry.reason),
          );
        }
      });
    }
  });
}
