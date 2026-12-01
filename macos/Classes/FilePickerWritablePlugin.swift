import Cocoa
import FlutterMacOS
import UniformTypeIdentifiers

enum FilePickerError: Error {
    case readError(message: String)
    case invalidArguments(message: String)
}

public class FilePickerWritablePlugin: NSObject, FlutterPlugin {
    private static let directoryChildIdentifierPrefix = "fpw_dir_child_v1:"

    private enum FileIdentifier {
        case fileBookmark(Data)
        case directoryChild(dirBookmark: Data, dirBookmarkBase64: String, relPath: String)
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        _ = FilePickerWritablePlugin(with: registrar)
    }
    
    private let channel: FlutterMethodChannel
    private let eventChannel: FlutterEventChannel
    private var _eventSink: FlutterEventSink? = nil
    private var _eventQueue: [[String: String]] = []
    private var isInitialized = false
    private var _initOpen: (url: URL, persistable: Bool)?
    private var _activeSecurityScopedUrls: [String: [URL]] = [:]

    init(with registrar: FlutterPluginRegistrar) {
        channel = FlutterMethodChannel(name: "design.codeux.file_picker_writable", binaryMessenger: registrar.messenger)
        eventChannel = FlutterEventChannel(name: "design.codeux.file_picker_writable/events", binaryMessenger: registrar.messenger)
        super.init()
        registrar.addMethodCallDelegate(self, channel: channel)
        registrar.addApplicationDelegate(self)
        eventChannel.setStreamHandler(self)
    }
    
    private func logDebug(_ message: String) {
        print("DEBUG", "FilePickerWritablePlugin:", message)
        sendEvent(event: ["type": "log", "level": "DEBUG", "message": message])
    }
    
    private func logError(_ message: String) {
        print("ERROR", "FilePickerWritablePlugin:", message)
        sendEvent(event: ["type": "log", "level": "ERROR", "message": message])
    }
    
    public func handleOpen(_ urls: [URL]) -> Bool {
        var handled = false
        for url in urls {
            logDebug("Opening URL: \(url)")
            if _handle(url: url, persistable: true) {
                handled = true
            }
        }
        return handled
    }
    
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        do {
            switch call.method {
            case "init":
                isInitialized = true
                if let (openUrl, persistable) = _initOpen {
                    _handleUrl(url: openUrl, persistable: persistable)
                    _initOpen = nil
                }
                result(true)
            case "openFilePicker":
                guard
                    let args = call.arguments as? Dictionary<String, Any>,
                    let allowedExtensions = args["allowedExtensions"] as? String else {
                        throw FilePickerError.invalidArguments(message: "Expected 'args'")
                }
                openFilePicker(allowedExtensions: allowedExtensions, result: result)
            case "openFilePickerForCreate":
                guard
                    let args = call.arguments as? Dictionary<String, Any>,
                    let path = args["path"] as? String else {
                        throw FilePickerError.invalidArguments(message: "Expected 'args'")
                }
                openFilePickerForCreate(path: path, result: result)
            case "openDirectoryPicker":
                openDirectoryPicker(result: result)
            case "readFileWithIdentifier":
                guard
                    let args = call.arguments as? Dictionary<String, Any>,
                    let identifier = args["identifier"] as? String else {
                        throw FilePickerError.invalidArguments(message: "Expected 'identifier'")
                }
                try readFile(identifier: identifier, result: result)
            case "closeFileWithIdentifier":
                guard
                    let args = call.arguments as? Dictionary<String, Any>,
                    let identifier = args["identifier"] as? String else {
                        throw FilePickerError.invalidArguments(message: "Expected 'identifier'")
                }
                try closeFile(identifier: identifier, result: result)
            case "writeFileWithIdentifier":
                guard let args = call.arguments as? Dictionary<String, Any>,
                    let identifier = args["identifier"] as? String,
                    let path = args["path"] as? String else {
                        throw FilePickerError.invalidArguments(message: "Expected 'identifier' and 'path' arguments.")
                }
                try writeFile(identifier: identifier, path: path, result: result)
            case "disposeIdentifier", "disposeAllIdentifiers":
                // macOS doesn't have a concept of disposing identifiers (bookmarks)
                result(nil)
            default:
                result(FlutterMethodNotImplemented)
            }
        } catch let error as FilePickerError {
            result(FlutterError(code: "FilePickerError", message: "\(error)", details: nil))
        } catch let error {
            result(FlutterError(code: "UnknownError", message: "\(error)", details: nil))
        }
    }
    
    private func _base64UrlEncode(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func _base64UrlDecode(_ string: String) -> Data? {
        guard !string.isEmpty else {
            return nil
        }
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        guard remainder != 1 else {
            return nil
        }
        let paddingLength = (4 - remainder) % 4
        if paddingLength > 0 {
            base64 += String(repeating: "=", count: paddingLength)
        }
        return Data(base64Encoded: base64)
    }

    private func _isValidRelativePath(_ relPath: String) -> Bool {
        if relPath.isEmpty || relPath == "." || relPath == ".." {
            return false
        }
        if relPath.contains("/") || relPath.contains("\\") || relPath.contains("..") || relPath.utf8.contains(0) {
            return false
        }
        return true
    }

    private func _isDirectChild(_ childUrl: URL, of folderUrl: URL) -> Bool {
        return childUrl.standardizedFileURL.deletingLastPathComponent().path == folderUrl.standardizedFileURL.path
    }

    private func _encodeDirectoryChildIdentifier(dirBookmarkBase64: String, relPath: String) throws -> String {
        guard !dirBookmarkBase64.isEmpty,
              Data(base64Encoded: dirBookmarkBase64) != nil,
              _isValidRelativePath(relPath) else {
            throw FilePickerError.invalidArguments(message: "Invalid directory child identifier components.")
        }
        let payload: [String: String] = [
            "dirBookmark": dirBookmarkBase64,
            "relPath": relPath,
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return FilePickerWritablePlugin.directoryChildIdentifierPrefix + _base64UrlEncode(jsonData)
    }

    private func _parseIdentifier(_ identifier: String) -> FileIdentifier? {
        if identifier.hasPrefix(FilePickerWritablePlugin.directoryChildIdentifierPrefix) {
            let encodedPayload = String(identifier.dropFirst(FilePickerWritablePlugin.directoryChildIdentifierPrefix.count))
            guard !encodedPayload.isEmpty, let jsonData = _base64UrlDecode(encodedPayload) else {
                return nil
            }
            guard let jsonObject = try? JSONSerialization.jsonObject(with: jsonData, options: []),
                  let dict = jsonObject as? [String: Any] else {
                return nil
            }
            guard let dirBookmarkBase64 = dict["dirBookmark"] as? String,
                  !dirBookmarkBase64.isEmpty,
                  let dirBookmark = Data(base64Encoded: dirBookmarkBase64),
                  !dirBookmark.isEmpty else {
                return nil
            }
            guard let relPath = dict["relPath"] as? String,
                  _isValidRelativePath(relPath) else {
                return nil
            }
            return .directoryChild(dirBookmark: dirBookmark, dirBookmarkBase64: dirBookmarkBase64, relPath: relPath)
        }
        guard !identifier.isEmpty, let bookmark = Data(base64Encoded: identifier), !bookmark.isEmpty else {
            return nil
        }
        return .fileBookmark(bookmark)
    }

    private func _retainSecurityScope(identifier: String, url: URL) {
        _activeSecurityScopedUrls[identifier, default: []].append(url)
    }

    private func _releaseSecurityScope(identifier: String) -> URL? {
        guard var urls = _activeSecurityScopedUrls[identifier], !urls.isEmpty else {
            return nil
        }
        let url = urls.removeLast()
        if urls.isEmpty {
            _activeSecurityScopedUrls.removeValue(forKey: identifier)
        } else {
            _activeSecurityScopedUrls[identifier] = urls
        }
        url.stopAccessingSecurityScopedResource()
        return url
    }

    private func _verifyReadableFile(url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            try? handle.close()
        }
        _ = try handle.read(upToCount: 1)
    }

    // MARK: - File Operations

    func readFile(identifier: String, result: @escaping FlutterResult) throws {
        guard let parsed = _parseIdentifier(identifier) else {
            result(FlutterError(code: "InvalidDataError", message: "Unable to decode bookmark.", details: nil))
            return
        }
        switch parsed {
        case .fileBookmark(let bookmark):
            var isStale: Bool = false
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
            logDebug("url: \(url) / isStale: \(isStale)")
            let securityScope = url.startAccessingSecurityScopedResource()
            if !securityScope {
                logDebug("Warning: startAccessingSecurityScopedResource is false for \(url).")
            }
            do {
                let refreshedBookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                let returnedIdentifier = refreshedBookmark.base64EncodedString()
                if securityScope {
                    _retainSecurityScope(identifier: returnedIdentifier, url: url)
                }
                result(_fileInfoResult(tempFile: url, originalURL: url, identifier: returnedIdentifier, persistable: true))
            } catch {
                if securityScope {
                    url.stopAccessingSecurityScopedResource()
                }
                throw error
            }
        case .directoryChild(let dirBookmark, _, let relPath):
            var isStale: Bool = false
            let folderUrl = try URL(resolvingBookmarkData: dirBookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
            logDebug("folderUrl: \(folderUrl) / relPath: \(relPath) / isStale: \(isStale)")
            let startedAccessing = folderUrl.startAccessingSecurityScopedResource()
            if !startedAccessing {
                logDebug("Warning: startAccessingSecurityScopedResource is false for \(folderUrl).")
            }
            let childUrl = folderUrl.appendingPathComponent(relPath, isDirectory: false)
            guard _isDirectChild(childUrl, of: folderUrl) else {
                if startedAccessing {
                    folderUrl.stopAccessingSecurityScopedResource()
                }
                result(FlutterError(code: "InvalidDataError", message: "Invalid relative path in directory bookmark.", details: nil))
                return
            }
            do {
                try _verifyReadableFile(url: childUrl)
                let returnedIdentifier: String
                if isStale {
                    let refreshedDirBookmark = try folderUrl.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                    returnedIdentifier = try _encodeDirectoryChildIdentifier(
                        dirBookmarkBase64: refreshedDirBookmark.base64EncodedString(),
                        relPath: relPath
                    )
                } else {
                    returnedIdentifier = identifier
                }
                if startedAccessing {
                    _retainSecurityScope(identifier: returnedIdentifier, url: folderUrl)
                }
                result(_fileInfoResult(tempFile: childUrl, originalURL: childUrl, identifier: returnedIdentifier, persistable: true))
            } catch {
                if startedAccessing {
                    folderUrl.stopAccessingSecurityScopedResource()
                }
                throw error
            }
        }
    }

    func closeFile(identifier: String, result: @escaping FlutterResult) throws {
        guard let parsed = _parseIdentifier(identifier) else {
            result(FlutterError(code: "InvalidDataError", message: "Unable to decode bookmark.", details: nil))
            return
        }
        switch parsed {
        case .fileBookmark(let bookmark):
            if let activeUrl = _releaseSecurityScope(identifier: identifier) {
                result(_fileInfoResult(tempFile: activeUrl, originalURL: activeUrl, identifier: identifier))
                return
            }
            var isStale: Bool = false
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
            logDebug("url: \(url) / isStale: \(isStale)")
            url.stopAccessingSecurityScopedResource()
            result(_fileInfoResult(tempFile: url, originalURL: url, identifier: identifier))
        case .directoryChild(let dirBookmark, _, let relPath):
            if let activeFolderUrl = _releaseSecurityScope(identifier: identifier) {
                let childUrl = activeFolderUrl.appendingPathComponent(relPath, isDirectory: false)
                result(_fileInfoResult(tempFile: childUrl, originalURL: childUrl, identifier: identifier))
                return
            }
            var isStale: Bool = false
            let folderUrl = try URL(resolvingBookmarkData: dirBookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
            logDebug("folderUrl: \(folderUrl) / relPath: \(relPath) / isStale: \(isStale)")
            let childUrl = folderUrl.appendingPathComponent(relPath, isDirectory: false)
            guard _isDirectChild(childUrl, of: folderUrl) else {
                result(FlutterError(code: "InvalidDataError", message: "Invalid relative path in directory bookmark.", details: nil))
                return
            }
            result(_fileInfoResult(tempFile: childUrl, originalURL: childUrl, identifier: identifier))
        }
    }

    func writeFile(identifier: String, path: String, result: @escaping FlutterResult) throws {
        guard let parsed = _parseIdentifier(identifier) else {
            throw FilePickerError.invalidArguments(message: "Unable to decode bookmark/identifier.")
        }
        let sourceFile = URL(fileURLWithPath: path)
        switch parsed {
        case .fileBookmark(let bookmark):
            var isStale: Bool = false
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
            logDebug("url: \(url) / isStale: \(isStale)")
            try _writeFile(path: path, destination: url)
            result(_fileInfoResult(tempFile: sourceFile, originalURL: url, identifier: identifier))
        case .directoryChild(let dirBookmark, _, let relPath):
            var isStale: Bool = false
            let folderUrl = try URL(resolvingBookmarkData: dirBookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
            logDebug("folderUrl: \(folderUrl) / relPath: \(relPath) / isStale: \(isStale)")
            let childUrl = folderUrl.appendingPathComponent(relPath, isDirectory: false)
            guard _isDirectChild(childUrl, of: folderUrl) else {
                throw FilePickerError.invalidArguments(message: "Invalid relative path in directory bookmark.")
            }
            try _writeFile(path: path, destination: childUrl, securityScopedDestination: folderUrl)
            result(_fileInfoResult(tempFile: sourceFile, originalURL: childUrl, identifier: identifier))
        }
    }

    private func _writeFile(path: String, destination: URL, securityScopedDestination: URL? = nil) throws {
        let sourceFile = URL(fileURLWithPath: path)
        let scopedDestination = securityScopedDestination ?? destination

        let destAccess = scopedDestination.startAccessingSecurityScopedResource()
        if !destAccess {
            logDebug("Warning: startAccessingSecurityScopedResource is false for \(scopedDestination) (destination)")
        }
        let sourceAccess = sourceFile.startAccessingSecurityScopedResource()
        if !sourceAccess {
            logDebug("Warning: startAccessingSecurityScopedResource is false for \(sourceFile) (sourceFile)")
        }
        defer {
            if destAccess {
                scopedDestination.stopAccessingSecurityScopedResource()
            }
            if sourceAccess {
                sourceFile.stopAccessingSecurityScopedResource()
            }
        }
        let data = try Data(contentsOf: sourceFile)
        try data.write(to: destination, options: .atomicWrite)
    }
    
    // MARK: - File Picker
    
    func openFilePickerForCreate(path: String, result: @escaping FlutterResult) {
        let sourceFile = URL(fileURLWithPath: path)
        
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = sourceFile.lastPathComponent
        panel.isExtensionHidden = false
        
        panel.begin { response in
            if response == .OK, let url = panel.url {
                do {
                    // Copy the source file to the selected destination
                    try self._writeFile(path: path, destination: url)
                    let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                    result(self._fileInfoResult(tempFile: url, originalURL: url, bookmark: bookmark))
                } catch let error {
                    result(FlutterError(code: "ErrorProcessingResult", message: "Error saving file to \(url): \(error)", details: nil))
                }
            } else {
                // User cancelled
                result(nil)
            }
        }
    }

    func openFilePicker(allowedExtensions: String, result: @escaping FlutterResult) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.canCreateDirectories = false
        panel.isExtensionHidden = false
        
        // Configure allowed content types based on extensions
        if #available(macOS 11.0, *) {
            var contentTypes: [UTType] = []
            if allowedExtensions.contains("media") {
                contentTypes = [UTType.audio, UTType.movie]
            } else if allowedExtensions.contains("subtitles") {
                contentTypes = [UTType.item]
            } else if allowedExtensions != "*" {
                // Parse comma-separated extensions
                let extensions = allowedExtensions.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                for ext in extensions {
                    if let utType = UTType(filenameExtension: ext) {
                        contentTypes.append(utType)
                    }
                }
            } else {
                // Allow any file when wildcard is provided
                contentTypes = [UTType.item]
            }
            if contentTypes.isEmpty {
                // Fallback to any file type if no content types were derived
                contentTypes = [UTType.item]
            }
            panel.allowedContentTypes = contentTypes
        } else {
            // Fallback for older macOS versions
            if allowedExtensions.contains("subtitles") || allowedExtensions == "*" {
                panel.allowedFileTypes = nil
            } else if allowedExtensions != "*" && !allowedExtensions.contains("media") {
                let extensions = allowedExtensions.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                panel.allowedFileTypes = extensions
            }
        }
        
        panel.begin { response in
            if response == .OK, let url = panel.url {
                do {
                    let fileInfo = try self._prepareUrlForReading(url: url, persistable: true)
                    result(fileInfo)
                } catch let error {
                    result(FlutterError(code: "ErrorProcessingResult", message: "Error handling result url \(url): \(error)", details: nil))
                }
            } else {
                // User cancelled
                result(nil)
            }
        }
    }

    func openDirectoryPicker(result: @escaping FlutterResult) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false

        panel.begin { [weak self] response in
            if response == .OK, let folderUrl = panel.url {
                guard let self = self else {
                    result(nil)
                    return
                }
                do {
                    result(try self._prepareDirectoryResult(folderUrl: folderUrl))
                } catch let error {
                    result(FlutterError(code: "ErrorProcessingResult", message: "Error handling directory url \(folderUrl): \(error)", details: nil))
                }
            } else {
                result(nil)
            }
        }
    }

    private func _prepareDirectoryResult(folderUrl: URL) throws -> [String: Any] {
        let startedAccessing = folderUrl.startAccessingSecurityScopedResource()
        defer {
            if startedAccessing {
                folderUrl.stopAccessingSecurityScopedResource()
            }
        }
        if !startedAccessing {
            logDebug("Warning: startAccessingSecurityScopedResource is false for \(folderUrl)")
        }

        let displayName = (try? folderUrl.resourceValues(forKeys: [.localizedNameKey]))?.localizedName ?? folderUrl.lastPathComponent
        let dirBookmark = try folderUrl.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        let dirBookmarkB64 = dirBookmark.base64EncodedString()

        let resourceKeys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isHiddenKey]
        let resourceKeySet = Set(resourceKeys)
        let children = try FileManager.default.contentsOfDirectory(
            at: folderUrl,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles]
        )

        let matchingChildren = children.filter { childUrl in
            let values = try? childUrl.resourceValues(forKeys: resourceKeySet)
            if values?.isHidden == true || values?.isDirectory == true || values?.isRegularFile != true {
                return false
            }
            return _isValidRelativePath(childUrl.lastPathComponent)
        }.sorted { lhs, rhs in
            lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
        }

        var files: [[String: String]] = []
        files.reserveCapacity(matchingChildren.count)
        for childUrl in matchingChildren {
            let childName = childUrl.lastPathComponent
            let childIdentifier = try _encodeDirectoryChildIdentifier(
                dirBookmarkBase64: dirBookmarkB64,
                relPath: childName
            )
            files.append([
                "identifier": childIdentifier,
                "persistable": "true",
                "uri": childUrl.absoluteString,
                "fileName": childName,
            ])
        }

        return [
            "name": displayName,
            "uri": folderUrl.absoluteString,
            "identifier": dirBookmarkB64,
            "files": files,
        ]
    }
    
    // MARK: - URL Handling
    
    private func _handle(url: URL, persistable: Bool) -> Bool {
        if (!isInitialized) {
            _initOpen = (url, persistable)
            return true
        }
        _handleUrl(url: url, persistable: persistable)
        return true
    }
    
    private func _handleUrl(url: URL, persistable: Bool) {
        do {
            if (url.isFileURL) {
                channel.invokeMethod("openFile", arguments: try _prepareUrlForReading(url: url, persistable: persistable)) { result in
                    // Handle completion if needed
                }
            } else {
                channel.invokeMethod("handleUri", arguments: url.absoluteString)
            }
        } catch let error {
            logError("Error handling open url for \(url): \(error)")
            channel.invokeMethod("handleError", arguments: [
                "message": "Error while handling openUrl for isFileURL=\(url.isFileURL): \(error)"
            ])
        }
    }
    
    private func _prepareUrlForReading(url: URL, persistable: Bool) throws -> [String: String] {
        let securityScope = url.startAccessingSecurityScopedResource()
        defer {
            if securityScope {
                url.stopAccessingSecurityScopedResource()
            }
        }
        if !securityScope {
            logDebug("Warning: startAccessingSecurityScopedResource is false for \(url)")
        }
        // Get bookmark for security-scoped access
        let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        return _fileInfoResult(tempFile: url, originalURL: url, bookmark: bookmark, persistable: persistable)
    }
    
    private func _fileInfoResult(tempFile: URL, originalURL: URL, bookmark: Data, persistable: Bool = true) -> [String: String] {
        return _fileInfoResult(
            tempFile: tempFile,
            originalURL: originalURL,
            identifier: bookmark.base64EncodedString(),
            persistable: persistable
        )
    }

    private func _fileInfoResult(tempFile: URL, originalURL: URL, identifier: String, persistable: Bool = true) -> [String: String] {
        return [
            "path": tempFile.path,
            "identifier": identifier,
            "persistable": "\(persistable)",
            "uri": originalURL.absoluteString,
            "fileName": originalURL.lastPathComponent,
        ]
    }
}

// MARK: - FlutterStreamHandler

extension FilePickerWritablePlugin: FlutterStreamHandler {
    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        _eventSink = events
        let queue = _eventQueue
        _eventQueue = []
        for item in queue {
            events(item)
        }
        return nil
    }
    
    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        _eventSink = nil
        return nil
    }
    
    private func sendEvent(event: [String: String]) {
        if let _eventSink = _eventSink {
            _eventSink(event)
        } else {
            _eventQueue.append(event)
        }
    }
}
