import FileProvider
import Flutter
import UniformTypeIdentifiers
import UIKit
import MobileCoreServices

enum FilePickerError: Error {
    case readError(message: String)
    case invalidArguments(message: String)
}

/// A failure while making a resolved URL readable. Keeps whether
/// security-scoped access could be started, so the caller can report it.
/// Its description is the underlying error's, so existing messages keep their text.
struct ReadPreparationError: Error, CustomStringConvertible {
    let underlying: Error
    let startedAccessing: Bool
    var description: String { return "\(underlying)" }
}

enum ICloudDownloadError: Error, CustomStringConvertible {
    case failed(fileName: String, underlying: Error)
    case timeout(fileName: String, timeoutSeconds: Int)

    var code: String {
        switch self {
        case .failed:
            return "ICLOUD_DOWNLOAD_FAILED"
        case .timeout:
            return "ICLOUD_DOWNLOAD_TIMEOUT"
        }
    }

    var underlyingError: Error? {
        switch self {
        case .failed(_, let underlying):
            return underlying
        case .timeout:
            return nil
        }
    }

    var description: String {
        switch self {
        case .failed(let fileName, let underlying):
            return "iCloud download failed for \(fileName): \(underlying)"
        case .timeout(let fileName, let timeoutSeconds):
            return "Timed out waiting \(timeoutSeconds)s for iCloud download of \(fileName)"
        }
    }
}

public class SwiftFilePickerWritablePlugin: NSObject, FlutterPlugin {

    private enum ActivePickerMode {
        case file
        case create
        case directory
        case fileOrDirectory
    }

    private struct DirectoryChildPayload: Codable {
        let dirBookmark: Data
        let relPath: String
    }

    private enum FileIdentifier {
        case fileBookmark(Data)
        case directoryChild(dirBookmark: Data, relPath: String)
    }

    private struct DownloadProgressSnapshot: Equatable {
        let fileExists: Bool
        let placeholderExists: Bool
        let downloadingStatus: URLUbiquitousItemDownloadingStatus?
        let allocatedSize: Int?
        let fileSize: Int?
    }

    private struct UbiquitousFileState {
        let fileExists: Bool
        let placeholderExists: Bool
        let isUbiquitous: Bool
        let downloadingStatus: URLUbiquitousItemDownloadingStatus?
        let isDownloading: Bool
        let downloadingError: Error?
        let allocatedSize: Int?
        let fileSize: Int?

        var progressSnapshot: DownloadProgressSnapshot {
            return DownloadProgressSnapshot(
                fileExists: fileExists,
                placeholderExists: placeholderExists,
                downloadingStatus: downloadingStatus,
                allocatedSize: allocatedSize,
                fileSize: fileSize
            )
        }

        var needsDownload: Bool {
            if !fileExists && placeholderExists {
                return true
            }
            if downloadingStatus == .notDownloaded {
                return true
            }
            if isDownloading && downloadingStatus != .current && downloadingStatus != .downloaded {
                return true
            }
            return false
        }

        var isDownloadedAndPresent: Bool {
            guard fileExists else {
                return false
            }
            if let status = downloadingStatus {
                return status == .current || status == .downloaded
            }
            return !placeholderExists
        }
    }

    private static let directoryChildIdentifierPrefix = "fpw_dir_child_v1:"
    private static let icloudDownloadStallTimeoutSeconds: TimeInterval = 60.0
    private static let icloudDownloadMaxTotalWaitSeconds: TimeInterval = 1800.0
    private static let icloudDownloadPollIntervalSeconds: TimeInterval = 0.25
    private static let icloudDownloadReKickIntervalSeconds: TimeInterval = 5.0

    private weak var _registrar: FlutterPluginRegistrar?
    private let _channel: FlutterMethodChannel
    private var _filePickerResult: FlutterResult?
    private var _activePickerMode: ActivePickerMode?
    private var isInitialized = false
    private var _pendingOpenRequests: [(url: URL, persistable: Bool)] = []
    private var _eventSink: FlutterEventSink? = nil
    private var _eventQueue: [[String: String]] = []
    private let _securityScopeLock = NSLock()
    private var _activeSecurityScopedUrls: [String: [URL]] = [:]

    public static func register(with registrar: FlutterPluginRegistrar) {
        _ = SwiftFilePickerWritablePlugin(registrar: registrar)
    }

    public init(registrar: FlutterPluginRegistrar) {

        let channel = FlutterMethodChannel(name: "design.codeux.file_picker_writable", binaryMessenger: registrar.messenger())
        _registrar = registrar
        _channel = channel

        super.init()

        registrar.addMethodCallDelegate(self, channel: channel)
        registrar.addApplicationDelegate(self)
        if #available(iOS 13.0, *) {
            registrar.addSceneDelegate(self)
        }

        let eventChannel = FlutterEventChannel(name: "design.codeux.file_picker_writable/events", binaryMessenger: registrar.messenger())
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

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        do {
            switch call.method {
            case "init":
                isInitialized = true
                let pendingOpenRequests = _pendingOpenRequests
                _pendingOpenRequests.removeAll()
                for request in pendingOpenRequests {
                    _handleUrl(url: request.url, persistable: request.persistable)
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
            case "openFileOrDirectoryPicker":
                openFileOrDirectoryPicker(result: result)
            case "readFileWithIdentifier":
                guard
                    let args = call.arguments as? Dictionary<String, Any>,
                    let identifier = args["identifier"] as? String else {
                        throw FilePickerError.invalidArguments(message: "Expected 'identifier'")
                }
                readFile(identifier: identifier, result: result)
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
                writeFile(identifier: identifier, path: path, result: result)
            case "disposeIdentifier", "disposeAllIdentifiers":
                // iOS doesn't have a concept of disposing identifiers (bookmarks)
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
    
    private static func _base64UrlEncode(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func _base64UrlDecode(_ value: String) -> Data? {
        guard !value.isEmpty else {
            return nil
        }
        var base64 = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        guard remainder != 1 else {
            return nil
        }
        let paddingLength = (4 - remainder) % 4
        if paddingLength > 0 {
            base64.append(String(repeating: "=", count: paddingLength))
        }
        return Data(base64Encoded: base64)
    }

    private static func _isValidRelativePath(_ relPath: String) -> Bool {
        if relPath.isEmpty || relPath == "." || relPath == ".." {
            return false
        }
        if relPath.contains("/") || relPath.contains("\\") || relPath.utf8.contains(0) {
            return false
        }
        return true
    }

    private static func _icloudPlaceholderRealName(for fileName: String) -> String? {
        let suffix = ".icloud"
        guard fileName.hasPrefix("."),
              fileName.hasSuffix(suffix),
              fileName.count > 1 + suffix.count else {
            return nil
        }
        let realName = String(fileName.dropFirst().dropLast(suffix.count))
        guard !realName.hasPrefix("."), _isValidRelativePath(realName) else {
            return nil
        }
        return realName
    }

    private static func _isDirectChild(_ childUrl: URL, of folderUrl: URL) -> Bool {
        return childUrl.standardizedFileURL.deletingLastPathComponent().path == folderUrl.standardizedFileURL.path
    }

    private static func _isDirectory(url: URL) -> Bool {
        let startedAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if startedAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private static func _encodeDirectoryChildIdentifier(dirBookmark: Data, relPath: String) throws -> String {
        guard !dirBookmark.isEmpty, _isValidRelativePath(relPath) else {
            throw FilePickerError.invalidArguments(message: "Invalid directory child identifier components.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let jsonData = try encoder.encode(DirectoryChildPayload(dirBookmark: dirBookmark, relPath: relPath))
        return directoryChildIdentifierPrefix + _base64UrlEncode(jsonData)
    }

    private static func _parseIdentifier(_ identifier: String) -> FileIdentifier? {
        if identifier.hasPrefix(directoryChildIdentifierPrefix) {
            let encodedPayload = String(identifier.dropFirst(directoryChildIdentifierPrefix.count))
            guard let jsonData = _base64UrlDecode(encodedPayload),
                  let payload = try? JSONDecoder().decode(DirectoryChildPayload.self, from: jsonData),
                  !payload.dirBookmark.isEmpty,
                  _isValidRelativePath(payload.relPath) else {
                return nil
            }
            return .directoryChild(dirBookmark: payload.dirBookmark, relPath: payload.relPath)
        }
        guard !identifier.isEmpty, let bookmark = Data(base64Encoded: identifier), !bookmark.isEmpty else {
            return nil
        }
        return .fileBookmark(bookmark)
    }

    private static func _icloudPlaceholderUrl(for url: URL) -> URL {
        return url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud", isDirectory: false)
    }

    private func _retainSecurityScope(identifier: String, url: URL) {
        _securityScopeLock.lock()
        _activeSecurityScopedUrls[identifier, default: []].append(url)
        _securityScopeLock.unlock()
    }

    private func _releaseSecurityScope(identifier: String) -> URL? {
        _securityScopeLock.lock()
        guard var urls = _activeSecurityScopedUrls[identifier], !urls.isEmpty else {
            _securityScopeLock.unlock()
            return nil
        }
        let url = urls.removeLast()
        if urls.isEmpty {
            _activeSecurityScopedUrls.removeValue(forKey: identifier)
        } else {
            _activeSecurityScopedUrls[identifier] = urls
        }
        _securityScopeLock.unlock()
        logDebug("Releasing active security scoped access for \(url)")
        url.stopAccessingSecurityScopedResource()
        return url
    }

    private static func _finishOnMain(_ result: @escaping FlutterResult, _ value: Any?) {
        if Thread.isMainThread {
            result(value)
        } else {
            DispatchQueue.main.async {
                result(value)
            }
        }
    }

    func readFile(identifier: String, result: @escaping FlutterResult) {
        guard let parsedIdentifier = SwiftFilePickerWritablePlugin._parseIdentifier(identifier) else {
            Self._finishOnMain(result, FlutterError(code: "InvalidDataError", message: "Unable to decode bookmark.", details: nil))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                Self._finishOnMain(result, FlutterError(code: "FILE_READ_FAILED", message: "Plugin instance was deallocated.", details: nil))
                return
            }
            switch parsedIdentifier {
            case .fileBookmark(let bookmark):
                var isStale: Bool = false
                let url: URL
                do {
                    url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
                } catch {
                    let readError = self._readErrorInfo(error: error, stage: "resolveBookmark", url: nil, isStale: nil, startedAccessing: nil)
                    self.logError("readFile failed to resolve bookmark: \(readError.code) \(readError.details)")
                    Self._finishOnMain(result, FlutterError(code: readError.code, message: readError.message, details: readError.details))
                    return
                }
                self.logDebug("url: \(url) / isStale: \(isStale)")
                if isStale {
                    self.logDebug("readFile: bookmark is stale for \(url.lastPathComponent); returning a refreshed identifier")
                }
                do {
                    let fileInfo = try self._prepareUrlForReading(url: url, persistable: true)
                    Self._finishOnMain(result, fileInfo)
                } catch {
                    let readError = self._readErrorInfo(error: error, stage: "read", url: url, isStale: isStale, startedAccessing: nil)
                    self.logError("readFile failed: \(readError.code) \(readError.details)")
                    Self._finishOnMain(result, FlutterError(code: readError.code, message: readError.message, details: readError.details))
                }

            case .directoryChild(let dirBookmark, let relPath):
                var isStale: Bool = false
                let folderUrl: URL
                do {
                    folderUrl = try URL(resolvingBookmarkData: dirBookmark, bookmarkDataIsStale: &isStale)
                } catch {
                    let readError = self._readErrorInfo(error: error, stage: "resolveBookmark", url: nil, isStale: nil, startedAccessing: nil)
                    self.logError("readFile failed to resolve directory bookmark: \(readError.code) \(readError.details)")
                    Self._finishOnMain(result, FlutterError(code: readError.code, message: readError.message, details: readError.details))
                    return
                }
                self.logDebug("directory url: \(folderUrl) / relPath: \(relPath) / isStale: \(isStale)")
                let startedAccessing = folderUrl.startAccessingSecurityScopedResource()
                var retainedScope = false
                defer {
                    if startedAccessing && !retainedScope {
                        folderUrl.stopAccessingSecurityScopedResource()
                    }
                }
                if !startedAccessing {
                    self.logDebug("Warning: startAccessingSecurityScopedResource is false for \(folderUrl)")
                }
                let childUrl = folderUrl.appendingPathComponent(relPath, isDirectory: false)
                guard SwiftFilePickerWritablePlugin._isDirectChild(childUrl, of: folderUrl) else {
                    Self._finishOnMain(result, FlutterError(code: "InvalidDataError", message: "Invalid relative path for directory child.", details: nil))
                    return
                }
                do {
                    try self._warmUpReadableFile(url: childUrl)
                    let returnedIdentifier: String
                    if isStale {
                        self.logDebug("readFile: directory bookmark is stale for \(childUrl.lastPathComponent); returning a refreshed identifier")
                        let refreshedDirBookmark = try folderUrl.bookmarkData()
                        returnedIdentifier = try SwiftFilePickerWritablePlugin._encodeDirectoryChildIdentifier(
                            dirBookmark: refreshedDirBookmark,
                            relPath: relPath
                        )
                    } else {
                        returnedIdentifier = identifier
                    }
                    if startedAccessing {
                        self._retainSecurityScope(identifier: returnedIdentifier, url: folderUrl)
                        retainedScope = true
                    }
                    let info = self._fileInfoResult(tempFile: childUrl, originalURL: childUrl, identifier: returnedIdentifier, persistable: true)
                    Self._finishOnMain(result, info)
                } catch {
                    let preparationError = ReadPreparationError(underlying: error, startedAccessing: startedAccessing)
                    let readError = self._readErrorInfo(error: preparationError, stage: "read", url: childUrl, isStale: isStale, startedAccessing: startedAccessing)
                    self.logError("readFile failed for directory child \(relPath): \(readError.code) \(readError.details)")
                    Self._finishOnMain(result, FlutterError(code: readError.code, message: readError.message, details: readError.details))
                }
            }
        }
    }

    private func _readErrorInfo(error: Error, stage: String, url: URL?, isStale: Bool?, startedAccessing: Bool?) -> (code: String, message: String, details: [String: Any]) {
        var underlyingError = error
        var startedAccessing = startedAccessing
        if let preparationError = error as? ReadPreparationError {
            underlyingError = preparationError.underlying
            startedAccessing = preparationError.startedAccessing
        }

        var downloadingStatus: URLUbiquitousItemDownloadingStatus? = nil
        if let url = url {
            var targetUrl = url
            targetUrl.removeAllCachedResourceValues()
            downloadingStatus = (try? targetUrl.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus
            if downloadingStatus == nil {
                var placeholderUrl = Self._icloudPlaceholderUrl(for: url)
                placeholderUrl.removeAllCachedResourceValues()
                downloadingStatus = (try? placeholderUrl.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus
            }
        }

        let nsError: NSError
        let nestedError: NSError?
        var code: String?
        if let icloudError = underlyingError as? ICloudDownloadError {
            code = icloudError.code
            if let cause = icloudError.underlyingError {
                nsError = cause as NSError
                nestedError = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            } else {
                nsError = icloudError as NSError
                nestedError = nil
            }
        } else {
            nsError = underlyingError as NSError
            nestedError = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            code = SwiftFilePickerWritablePlugin._readErrorCode(nsError)
                ?? nestedError.flatMap { SwiftFilePickerWritablePlugin._readErrorCode($0) }
        }

        if code == nil && stage == "resolveBookmark" {
            code = "BookmarkInvalid"
        }
        if code == nil && downloadingStatus == .notDownloaded {
            code = "FileNotDownloaded"
        }
        if code == nil && startedAccessing == false {
            code = "PermissionDenied"
        }

        var details: [String: Any] = [
            "stage": stage,
            "domain": nsError.domain,
            "code": nsError.code,
        ]
        if let nestedError = nestedError {
            details["underlyingDomain"] = nestedError.domain
            details["underlyingCode"] = nestedError.code
        }
        if let isStale = isStale {
            details["isStale"] = isStale
        }
        if let startedAccessing = startedAccessing {
            details["startAccessing"] = startedAccessing
        }
        if let url = url {
            details["fileName"] = url.lastPathComponent
        }
        if let downloadingStatus = downloadingStatus {
            details["downloadingStatus"] = downloadingStatus.rawValue
        }
        let fallbackCode = stage == "read" ? "FILE_READ_FAILED" : "UnknownError"
        return (code: code ?? fallbackCode, message: "\(underlyingError)", details: details)
    }

    /// The reason code for one error, or nil when its domain and code say nothing specific.
    private static func _readErrorCode(_ error: NSError) -> String? {
        switch error.domain {
        case NSCocoaErrorDomain:
            switch error.code {
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
                return "FileNotFound"
            case NSFileReadNoPermissionError:
                return "PermissionDenied"
            case NSUbiquitousFileUnavailableError:
                return "FileNotDownloaded"
            default:
                return nil
            }
        case NSPOSIXErrorDomain:
            switch error.code {
            case Int(ENOENT):
                return "FileNotFound"
            case Int(EACCES), Int(EPERM):
                return "PermissionDenied"
            default:
                return nil
            }
        case NSFileProviderErrorDomain:
            switch error.code {
            case NSFileProviderError.Code.noSuchItem.rawValue:
                return "FileNotFound"
            default:
                return "ProviderUnavailable"
            }
        default:
            return nil
        }
    }
    
    func closeFile(identifier: String, result: @escaping FlutterResult) throws {
        guard let parsedIdentifier = SwiftFilePickerWritablePlugin._parseIdentifier(identifier) else {
            result(FlutterError(code: "InvalidDataError", message: "Unable to decode bookmark.", details: nil))
            return
        }
        switch parsedIdentifier {
        case .fileBookmark(let bookmark):
            if let activeUrl = _releaseSecurityScope(identifier: identifier) {
                result(_fileInfoResult(tempFile: activeUrl, originalURL: activeUrl, identifier: identifier))
                return
            }
            var isStale: Bool = false
            let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
            logDebug("url: \(url) / isStale: \(isStale)");
            url.stopAccessingSecurityScopedResource()
            result(_fileInfoResult(tempFile: url, originalURL: url, identifier: identifier))

        case .directoryChild(let dirBookmark, let relPath):
            if let activeFolderUrl = _releaseSecurityScope(identifier: identifier) {
                let childUrl = activeFolderUrl.appendingPathComponent(relPath, isDirectory: false)
                result(_fileInfoResult(tempFile: childUrl, originalURL: childUrl, identifier: identifier))
                return
            }
            var isStale: Bool = false
            let folderUrl = try URL(resolvingBookmarkData: dirBookmark, bookmarkDataIsStale: &isStale)
            logDebug("directory url: \(folderUrl) / relPath: \(relPath) / isStale: \(isStale)")
            let childUrl = folderUrl.appendingPathComponent(relPath, isDirectory: false)
            guard SwiftFilePickerWritablePlugin._isDirectChild(childUrl, of: folderUrl) else {
                result(FlutterError(code: "InvalidDataError", message: "Invalid relative path for directory child.", details: nil))
                return
            }
            result(_fileInfoResult(tempFile: childUrl, originalURL: childUrl, identifier: identifier))
        }
    }
    
    func writeFile(identifier: String, path: String, result: @escaping FlutterResult) {
        guard let parsedIdentifier = SwiftFilePickerWritablePlugin._parseIdentifier(identifier) else {
            Self._finishOnMain(result, FlutterError(code: "FilePickerError", message: "\(FilePickerError.invalidArguments(message: "Unable to decode bookmark/identifier."))", details: nil))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                Self._finishOnMain(result, FlutterError(code: "UnknownError", message: "Plugin instance was deallocated.", details: nil))
                return
            }
            do {
                switch parsedIdentifier {
                case .fileBookmark(let bookmark):
                    var isStale: Bool = false
                    let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
                    self.logDebug("url: \(url) / isStale: \(isStale)")
                    try self._writeFile(path: path, destination: url)
                    let sourceFile = URL(fileURLWithPath: path)
                    let info = self._fileInfoResult(tempFile: sourceFile, originalURL: url, bookmark: bookmark)
                    Self._finishOnMain(result, info)

                case .directoryChild(let dirBookmark, let relPath):
                    var isStale: Bool = false
                    let folderUrl = try URL(resolvingBookmarkData: dirBookmark, bookmarkDataIsStale: &isStale)
                    self.logDebug("directory url: \(folderUrl) / relPath: \(relPath) / isStale: \(isStale)")
                    let childUrl = folderUrl.appendingPathComponent(relPath, isDirectory: false)
                    guard SwiftFilePickerWritablePlugin._isDirectChild(childUrl, of: folderUrl) else {
                        throw FilePickerError.invalidArguments(message: "Invalid relative path for directory child.")
                    }
                    try self._writeFile(path: path, destination: childUrl, securityScopedDestination: folderUrl)
                    let sourceFile = URL(fileURLWithPath: path)
                    let info = self._fileInfoResult(tempFile: sourceFile, originalURL: childUrl, identifier: identifier)
                    Self._finishOnMain(result, info)
                }
            } catch let error as FilePickerError {
                Self._finishOnMain(result, FlutterError(code: "FilePickerError", message: "\(error)", details: nil))
            } catch {
                Self._finishOnMain(result, FlutterError(code: "UnknownError", message: "\(error)", details: nil))
            }
        }
    }
    
    private func _writeFile(path: String, destination: URL, securityScopedDestination: URL? = nil) throws {
        let sourceFile = URL(fileURLWithPath: path)
        let scopeUrl = securityScopedDestination ?? destination

        let destAccess = scopeUrl.startAccessingSecurityScopedResource()
        if !destAccess {
            logDebug("Warning: startAccessingSecurityScopedResource is false for \(scopeUrl) (destination)")
        }
        let sourceAccess = sourceFile.startAccessingSecurityScopedResource()
        if !sourceAccess {
            logDebug("Warning: startAccessingSecurityScopedResource is false for \(sourceFile) (sourceFile)")
        }
        defer {
            if destAccess {
                scopeUrl.stopAccessingSecurityScopedResource()
            }
            if sourceAccess {
                sourceFile.stopAccessingSecurityScopedResource()
            }
        }
        let data = try Data(contentsOf: sourceFile)
        try data.write(to: destination, options: .atomicWrite)
    }
    
    func openFilePickerForCreate(path: String, result: @escaping FlutterResult) {
        if (_filePickerResult != nil) {
            result(FlutterError(code: "DuplicatedCall", message: "Only one file open call at a time.", details: nil))
            return
        }
        _filePickerResult = result
        _activePickerMode = .create
        guard let viewController = _registrar?.viewController else {
            _sendFilePickerResult(FlutterError(code: "ViewControllerUnavailable", message: "No Flutter view controller is available.", details: nil))
            return
        }
        let sourceFile = URL(fileURLWithPath: path)
        let ctrl: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            ctrl = UIDocumentPickerViewController(forExporting: [sourceFile], asCopy: true)
        } else {
            ctrl = UIDocumentPickerViewController(url: sourceFile, in: .exportToService)
        }
        ctrl.delegate = self
        ctrl.modalPresentationStyle = .currentContext
        viewController.present(ctrl, animated: true, completion: nil)
    }

    func openFilePicker(allowedExtensions: String, result: @escaping FlutterResult) {
        if (_filePickerResult != nil) {
            result(FlutterError(code: "DuplicatedCall", message: "Only one file open call at a time.", details: nil))
            return
        }
        _filePickerResult = result
        _activePickerMode = .file
        guard let viewController = _registrar?.viewController else {
            _sendFilePickerResult(FlutterError(code: "ViewControllerUnavailable", message: "No Flutter view controller is available.", details: nil))
            return
        }
        var documentTypes: [UTType] = []
        if (allowedExtensions.contains("media")) {
            documentTypes = [UTType.audio, UTType.movie]
        } else if (allowedExtensions.contains("subtitles")) {
            documentTypes.append(UTType.item)
        } else {
            documentTypes.append(UTType.item)
        }
        let ctrl = UIDocumentPickerViewController(forOpeningContentTypes: documentTypes, asCopy: false)
        ctrl.delegate = self
        ctrl.modalPresentationStyle = .overCurrentContext
        viewController.present(ctrl, animated: true, completion: nil)
    }

    func openDirectoryPicker(result: @escaping FlutterResult) {
        if (_filePickerResult != nil) {
            result(FlutterError(code: "DuplicatedCall", message: "Only one file open call at a time.", details: nil))
            return
        }
        _filePickerResult = result
        _activePickerMode = .directory
        guard let viewController = _registrar?.viewController else {
            _sendFilePickerResult(FlutterError(code: "ViewControllerUnavailable", message: "No Flutter view controller is available.", details: nil))
            return
        }
        let ctrl: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            ctrl = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.folder], asCopy: false)
        } else {
            ctrl = UIDocumentPickerViewController(documentTypes: [kUTTypeFolder as String], in: .open)
        }
        ctrl.delegate = self
        ctrl.modalPresentationStyle = .overCurrentContext
        viewController.present(ctrl, animated: true, completion: nil)
    }

    func openFileOrDirectoryPicker(result: @escaping FlutterResult) {
        if (_filePickerResult != nil) {
            result(FlutterError(code: "DuplicatedCall", message: "Only one file open call at a time.", details: nil))
            return
        }
        _filePickerResult = result
        _activePickerMode = .fileOrDirectory
        guard let viewController = _registrar?.viewController else {
            _sendFilePickerResult(FlutterError(code: "ViewControllerUnavailable", message: "No Flutter view controller is available.", details: nil))
            return
        }
        let ctrl: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            ctrl = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item, UTType.folder], asCopy: false)
        } else {
            ctrl = UIDocumentPickerViewController(documentTypes: [kUTTypeItem as String, kUTTypeFolder as String], in: .open)
        }
        ctrl.delegate = self
        ctrl.modalPresentationStyle = .overCurrentContext
        viewController.present(ctrl, animated: true, completion: nil)
    }

    private func _copyToTempDirectory(url: URL) throws -> URL {
        let tempDir = NSURL.fileURL(withPath: NSTemporaryDirectory(), isDirectory: true)
        let tempFile = tempDir.appendingPathComponent("\(UUID().uuidString)_\(url.lastPathComponent)")
        // Copy the file with coordination to ensure e.g. cloud documents are
        // downloaded or updated with the latest content
        var coordError: NSError? = nil
        var copyError: Error? = nil
        NSFileCoordinator().coordinate(readingItemAt: url, error: &coordError) { url in
            do {
                // This is the best, safest place to do the copy
                try FileManager.default.copyItem(at: url, to: tempFile)
            } catch let error {
                copyError = error
            }
        }
        if let coordError = coordError {
            logDebug("Error coordinating access to \(url): \(coordError)")
            copyError = nil
            // Try again without coordination because e.g. if the device is
            // offline and the content provider is cloud-based then the
            // coordination will fail but we might still be able to access a
            // cached copy of the file
            do {
                try FileManager.default.copyItem(at: url, to: tempFile)
            } catch let error {
                copyError = error
            }
        }
        if let copyError = copyError {
            NSLog("Unable to copy file: \(copyError)")
            throw copyError
        }
        return tempFile
    }
    
    private func _prepareUrlForReading(url: URL, persistable: Bool, retainSecurityScope: Bool = true) throws -> [String: String] {
        let securityScope = url.startAccessingSecurityScopedResource()
        var retainedScope = false
        defer {
            if securityScope && !retainedScope {
                url.stopAccessingSecurityScopedResource()
            }
        }
        if !securityScope {
            logDebug("Warning: startAccessingSecurityScopedResource is false for \(url)")
        }
        do {
            try _warmUpReadableFile(url: url)
            let bookmark = try url.bookmarkData()
            let identifier = bookmark.base64EncodedString()
            if securityScope && retainSecurityScope {
                _retainSecurityScope(identifier: identifier, url: url)
                retainedScope = true
            }
            return _fileInfoResult(tempFile: url, originalURL: url, bookmark: bookmark, persistable: persistable)
        } catch {
            throw ReadPreparationError(underlying: error, startedAccessing: securityScope)
        }
    }

    private func _prepareDirectoryResult(folderUrl: URL) throws -> [String: Any] {
        let startedAccessing = folderUrl.startAccessingSecurityScopedResource()
        if !startedAccessing {
            logDebug("Warning: startAccessingSecurityScopedResource is false for \(folderUrl)")
        }
        defer {
            if startedAccessing {
                folderUrl.stopAccessingSecurityScopedResource()
            }
        }
        do {
            let displayName = (try? folderUrl.resourceValues(forKeys: [.localizedNameKey]))?.localizedName ?? folderUrl.lastPathComponent
            let dirBookmark = try folderUrl.bookmarkData()
            let dirBookmarkB64 = dirBookmark.base64EncodedString()

            let resourceKeys: Set<URLResourceKey> = [
                .isRegularFileKey,
                .isDirectoryKey,
                .isHiddenKey,
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey,
            ]
            var coordError: NSError? = nil
            var enumerationError: Error? = nil
            var children: [URL] = []

            NSFileCoordinator().coordinate(readingItemAt: folderUrl, options: [], error: &coordError) { coordinatedFolderUrl in
                do {
                    children = try FileManager.default.contentsOfDirectory(
                        at: coordinatedFolderUrl,
                        includingPropertiesForKeys: Array(resourceKeys),
                        options: []
                    )
                } catch {
                    enumerationError = error
                }
            }
            if let coordError = coordError {
                throw coordError
            }
            if let enumerationError = enumerationError {
                throw enumerationError
            }

            var entriesByName: [String: URL] = [:]
            var evictedFileNames: Set<String> = []
            for childUrl in children {
                let rawName = childUrl.lastPathComponent
                let values = try? childUrl.resourceValues(forKeys: resourceKeys)
                if let realName = Self._icloudPlaceholderRealName(for: rawName) {
                    if values?.isDirectory == true {
                        continue
                    }
                    if entriesByName[realName] == nil {
                        entriesByName[realName] = folderUrl.appendingPathComponent(realName, isDirectory: false)
                    }
                    evictedFileNames.insert(realName)
                } else {
                    if rawName.hasPrefix(".") ||
                        values?.isHidden == true ||
                        values?.isDirectory == true ||
                        values?.isRegularFile != true ||
                        !Self._isValidRelativePath(rawName) {
                        continue
                    }
                    entriesByName[rawName] = folderUrl.appendingPathComponent(rawName, isDirectory: false)
                    if values?.isUbiquitousItem == true && values?.ubiquitousItemDownloadingStatus == .notDownloaded {
                        evictedFileNames.insert(rawName)
                    }
                }
            }

            let sortedEntries = entriesByName
                .map { (name: $0.key, url: $0.value) }
                .sorted { lhs, rhs in
                    lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }

            let orderedEvictedNames = sortedEntries
                .map { $0.name }
                .filter { evictedFileNames.contains($0) }
            if !orderedEvictedNames.isEmpty {
                _preKickUbiquitousDownloads(dirBookmark: dirBookmark, fileNames: orderedEvictedNames)
            }

            let files: [[String: String]] = try sortedEntries.map { entry in
                let childIdentifier = try Self._encodeDirectoryChildIdentifier(
                    dirBookmark: dirBookmark,
                    relPath: entry.name
                )
                return [
                    "identifier": childIdentifier,
                    "persistable": "true",
                    "uri": entry.url.absoluteString,
                    "fileName": entry.name,
                ]
            }

            return [
                "name": displayName,
                "uri": folderUrl.absoluteString,
                "identifier": dirBookmarkB64,
                "files": files,
            ]
        } catch {
            throw ReadPreparationError(underlying: error, startedAccessing: startedAccessing)
        }
    }

    private func _preKickUbiquitousDownloads(dirBookmark: Data, fileNames: [String]) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else {
                return
            }
            var isStale = false
            guard let folderUrl = try? URL(resolvingBookmarkData: dirBookmark, bookmarkDataIsStale: &isStale) else {
                return
            }
            let startedAccessing = folderUrl.startAccessingSecurityScopedResource()
            defer {
                if startedAccessing {
                    folderUrl.stopAccessingSecurityScopedResource()
                }
            }
            self.logDebug("Pre-kicking iCloud downloads for \(fileNames.count) evicted file(s) in \(folderUrl.lastPathComponent)")
            for name in fileNames {
                let childUrl = folderUrl.appendingPathComponent(name, isDirectory: false)
                guard Self._isDirectChild(childUrl, of: folderUrl) else {
                    continue
                }
                self._startUbiquitousDownload(url: childUrl, placeholderUrl: Self._icloudPlaceholderUrl(for: childUrl))
            }
        }
    }

    private func _inspectUbiquitousState(url: URL, placeholderUrl: URL) -> UbiquitousFileState {
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemDownloadingErrorKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey,
        ]
        let fileExists = FileManager.default.fileExists(atPath: url.path)
        let placeholderExists = FileManager.default.fileExists(atPath: placeholderUrl.path)

        var values: URLResourceValues? = nil
        if fileExists {
            var targetUrl = url
            targetUrl.removeAllCachedResourceValues()
            values = try? targetUrl.resourceValues(forKeys: keys)
        }
        if values == nil && placeholderExists {
            var targetPlaceholder = placeholderUrl
            targetPlaceholder.removeAllCachedResourceValues()
            values = try? targetPlaceholder.resourceValues(forKeys: keys)
        }

        return UbiquitousFileState(
            fileExists: fileExists,
            placeholderExists: placeholderExists,
            isUbiquitous: (values?.isUbiquitousItem ?? false) || placeholderExists,
            downloadingStatus: values?.ubiquitousItemDownloadingStatus,
            isDownloading: values?.ubiquitousItemIsDownloading ?? false,
            downloadingError: values?.ubiquitousItemDownloadingError,
            allocatedSize: values?.totalFileAllocatedSize ?? values?.fileAllocatedSize,
            fileSize: values?.fileSize
        )
    }

    private func _startUbiquitousDownload(url: URL, placeholderUrl: URL) {
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            return
        } catch {
            logDebug("startDownloadingUbiquitousItem(\(url.lastPathComponent)) error: \(error)")
        }
        if FileManager.default.fileExists(atPath: placeholderUrl.path) {
            do {
                try FileManager.default.startDownloadingUbiquitousItem(at: placeholderUrl)
            } catch {
                logDebug("startDownloadingUbiquitousItem(placeholder for \(url.lastPathComponent)) error: \(error)")
            }
        }
    }

    private func _waitForUbiquitousDownloadIfNeeded(url: URL, maxDeadline: Date) throws {
        let placeholderUrl = Self._icloudPlaceholderUrl(for: url)
        var state = _inspectUbiquitousState(url: url, placeholderUrl: placeholderUrl)
        if let downloadError = state.downloadingError {
            logError("iCloud download error for \(url.lastPathComponent): \(downloadError)")
            throw ICloudDownloadError.failed(fileName: url.lastPathComponent, underlying: downloadError)
        }
        if !state.needsDownload {
            return
        }

        logDebug("Waiting for iCloud download of \(url.lastPathComponent) (exists=\(state.fileExists), placeholder=\(state.placeholderExists), status=\(state.downloadingStatus?.rawValue ?? "nil"))")
        _startUbiquitousDownload(url: url, placeholderUrl: placeholderUrl)

        var lastProgressAt = Date()
        var lastKickAt = lastProgressAt
        var lastSnapshot = state.progressSnapshot
        var highestAllocatedSize = state.allocatedSize ?? 0
        var highestFileSize = state.fileSize ?? 0

        while true {
            let now = Date()
            if now >= maxDeadline {
                break
            }
            if now.timeIntervalSince(lastProgressAt) >= Self.icloudDownloadStallTimeoutSeconds {
                break
            }

            Thread.sleep(forTimeInterval: Self.icloudDownloadPollIntervalSeconds)
            let pollTime = Date()
            state = _inspectUbiquitousState(url: url, placeholderUrl: placeholderUrl)
            if let downloadError = state.downloadingError {
                logError("iCloud download error for \(url.lastPathComponent): \(downloadError)")
                throw ICloudDownloadError.failed(fileName: url.lastPathComponent, underlying: downloadError)
            }
            if state.isDownloadedAndPresent {
                logDebug("iCloud download finished for \(url.lastPathComponent)")
                return
            }
            if !state.fileExists && !state.placeholderExists {
                return
            }

            let snapshot = state.progressSnapshot
            var madeProgress = false
            if let allocated = state.allocatedSize, allocated > highestAllocatedSize {
                highestAllocatedSize = allocated
                madeProgress = true
            }
            if let size = state.fileSize, size > highestFileSize {
                highestFileSize = size
                madeProgress = true
            }
            if snapshot.fileExists != lastSnapshot.fileExists
                || snapshot.placeholderExists != lastSnapshot.placeholderExists
                || snapshot.downloadingStatus != lastSnapshot.downloadingStatus {
                madeProgress = true
            }
            if state.isDownloading {
                madeProgress = true
            }

            if madeProgress {
                lastProgressAt = pollTime
            } else if pollTime.timeIntervalSince(lastKickAt) >= Self.icloudDownloadReKickIntervalSeconds {
                lastKickAt = pollTime
                _startUbiquitousDownload(url: url, placeholderUrl: placeholderUrl)
            }
            lastSnapshot = snapshot
        }

        state = _inspectUbiquitousState(url: url, placeholderUrl: placeholderUrl)
        if let downloadError = state.downloadingError {
            logError("iCloud download error for \(url.lastPathComponent): \(downloadError)")
            throw ICloudDownloadError.failed(fileName: url.lastPathComponent, underlying: downloadError)
        }
        if state.isDownloadedAndPresent {
            return
        }
        if state.needsDownload {
            let stalledSeconds = Int(Date().timeIntervalSince(lastProgressAt))
            logError("iCloud download stalled for \(url.lastPathComponent) after \(stalledSeconds)s without progress")
            throw ICloudDownloadError.timeout(
                fileName: url.lastPathComponent,
                timeoutSeconds: max(stalledSeconds, Int(Self.icloudDownloadStallTimeoutSeconds))
            )
        }
    }

    private static func _isTransientICloudReadError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if _isTransientICloudNSError(nsError) {
            return true
        }
        if let nested = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return _isTransientICloudNSError(nested)
        }
        return false
    }

    private static func _isTransientICloudNSError(_ error: NSError) -> Bool {
        switch error.domain {
        case NSCocoaErrorDomain:
            return error.code == NSFileNoSuchFileError
                || error.code == NSFileReadNoSuchFileError
                || error.code == NSUbiquitousFileUnavailableError
        case NSPOSIXErrorDomain:
            return error.code == Int(ENOENT)
        default:
            return false
        }
    }

    private func _warmUpReadableFile(url: URL) throws {
        let maxDeadline = Date().addingTimeInterval(Self.icloudDownloadMaxTotalWaitSeconds)
        let placeholderUrl = Self._icloudPlaceholderUrl(for: url)
        try _waitForUbiquitousDownloadIfNeeded(url: url, maxDeadline: maxDeadline)

        var stallStart: Date? = nil
        while true {
            var coordinationError: NSError? = nil
            var readError: Error? = nil

            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedUrl in
                do {
                    let handle = try FileHandle(forReadingFrom: coordinatedUrl)
                    defer {
                        handle.closeFile()
                    }
                    _ = try handle.read(upToCount: 1)
                } catch let error {
                    readError = error
                }
            }

            if coordinationError == nil && readError == nil {
                return
            }

            let attemptError: Error = coordinationError ?? readError!
            let state = _inspectUbiquitousState(url: url, placeholderUrl: placeholderUrl)
            if let downloadError = state.downloadingError {
                logError("iCloud download error during coordinated read of \(url.lastPathComponent): \(downloadError)")
                throw ICloudDownloadError.failed(fileName: url.lastPathComponent, underlying: downloadError)
            }

            let shouldRetry = Self._isTransientICloudReadError(attemptError)
                && (state.needsDownload || state.isUbiquitous || state.placeholderExists)
            if !shouldRetry {
                throw attemptError
            }

            let now = Date()
            if state.isDownloading {
                stallStart = nil
            } else if stallStart == nil {
                stallStart = now
            }

            let stalled = stallStart.map { now.timeIntervalSince($0) >= Self.icloudDownloadStallTimeoutSeconds } ?? false
            if stalled || now >= maxDeadline {
                logError("Timed out coordinating stalled iCloud file \(url.lastPathComponent): \(attemptError)")
                throw ICloudDownloadError.timeout(
                    fileName: url.lastPathComponent,
                    timeoutSeconds: Int(Self.icloudDownloadStallTimeoutSeconds)
                )
            }

            logDebug("Transient iCloud read error for \(url.lastPathComponent): \(attemptError); retrying download wait")
            _startUbiquitousDownload(url: url, placeholderUrl: placeholderUrl)
            if state.needsDownload {
                try _waitForUbiquitousDownloadIfNeeded(url: url, maxDeadline: maxDeadline)
            } else {
                Thread.sleep(forTimeInterval: Self.icloudDownloadPollIntervalSeconds)
            }
        }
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

    private func _sendFilePickerResult(_ result: Any?) {
        let deliver = {
            if let _result = self._filePickerResult {
                _result(result)
            }
            self._filePickerResult = nil
            self._activePickerMode = nil
        }
        if Thread.isMainThread {
            deliver()
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }
}

extension SwiftFilePickerWritablePlugin : UIDocumentPickerDelegate {

    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let pickerMode = _activePickerMode
        guard let url = urls.first else {
            return _sendFilePickerResult(nil)
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                return
            }
            do {
                let response: Any
                if pickerMode == .directory {
                    response = try self._prepareDirectoryResult(folderUrl: url)
                } else if pickerMode == .fileOrDirectory {
                    if SwiftFilePickerWritablePlugin._isDirectory(url: url) {
                        let dirMap = try self._prepareDirectoryResult(folderUrl: url)
                        response = ["type": "directory", "directory": dirMap]
                    } else {
                        let fileMap = try self._prepareUrlForReading(url: url, persistable: true, retainSecurityScope: false)
                        response = ["type": "file", "file": fileMap]
                    }
                } else {
                    response = try self._prepareUrlForReading(url: url, persistable: true)
                }
                DispatchQueue.main.async {
                    self._sendFilePickerResult(response)
                }
            } catch {
                let readError = self._readErrorInfo(error: error, stage: "read", url: url, isStale: nil, startedAccessing: nil)
                let label: String
                switch pickerMode {
                case .directory:
                    label = "directory"
                case .fileOrDirectory:
                    label = "selection"
                default:
                    label = "file"
                }
                self.logError("Picked \(label) is not readable: \(readError.code) \(readError.details)")
                var details = readError.details
                details["reason"] = readError.code
                let flutterError = FlutterError(
                    code: "ErrorProcessingResult",
                    message: "Error handling result url \(url): \(error)",
                    details: details
                )
                DispatchQueue.main.async {
                    self._sendFilePickerResult(flutterError)
                }
            }
        }
    }
        
    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        _sendFilePickerResult(nil)
    }
    
}

// application delegate methods..
extension SwiftFilePickerWritablePlugin: FlutterApplicationLifeCycleDelegate {
    public func application(_ application: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey : Any] = [:]) -> Bool {
        logDebug("Opening URL \(url) - options: \(options)")
        let persistable: Bool
        if #available(iOS 9.0, *) {
            // Will be true for files received by "Open in", false for "Copy to"
            persistable = options[.openInPlace] as? Bool ?? false
        } else {
            // Prior to iOS 9.0 files must not be openable in-place?
            persistable = false
        }
        return _handle(url: url, persistable: persistable)
    }
    
    public func application(_ application: UIApplication, handleOpen url: URL) -> Bool {
        logDebug("handleOpen for \(url)")
        // This is an old API predating open-in-place support(?)
        return _handle(url: url, persistable: false)
    }
    
    public func application(_ application: UIApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([Any]) -> Void) -> Bool {
        return _handle(userActivity: userActivity)
    }

    private func _handle(userActivity: NSUserActivity) -> Bool {
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
            let incomingURL = userActivity.webpageURL else {
            logDebug("Unsupported user activity. \(userActivity)")
            return false
        }
        logDebug("continue userActivity webpageURL: \(incomingURL)")
        // TODO: Confirm that persistable should be true here
        return _handle(url: incomingURL, persistable: true)
    }

    @available(iOS 13.0, *)
    private func _handle(urlContext: UIOpenURLContext) -> Bool {
        logDebug("Opening URL \(urlContext.url) - options: \(urlContext.options)")
        return _handle(url: urlContext.url, persistable: urlContext.options.openInPlace)
    }
    
    private func _handle(url: URL, persistable: Bool) -> Bool {
//        if (!url.isFileURL) {
//            logDebug("url \(url) is not a file url. ignoring it for now.")
//            return false
//        }
        if (!isInitialized) {
            _pendingOpenRequests.append((url, persistable))
            return true
        }
        _handleUrl(url: url, persistable: persistable)
        return true
    }
    
    private func _handleUrl(url: URL, persistable: Bool) {
        if !url.isFileURL {
            _channel.invokeMethod("handleUri", arguments: url.absoluteString)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                return
            }
            do {
                let fileInfo = try self._prepareUrlForReading(url: url, persistable: persistable)
                DispatchQueue.main.async {
                    self._channel.invokeMethod("openFile", arguments: fileInfo) { _ in
                        guard !persistable else {
                            return
                        }
                        if self._isInboxFile(url) {
                            do {
                                try FileManager.default.removeItem(at: url)
                            } catch let error {
                                self.logError("Failed to delete inbox file \(url); error: \(error)")
                            }
                        } else {
                            self.logError("Unexpected non-persistable file \(url)")
                        }
                    }
                }
            } catch let error {
                self.logError("Error handling open url for \(url): \(error)")
                let readError = self._readErrorInfo(error: error, stage: "read", url: url, isStale: nil, startedAccessing: nil)
                let arguments: [String: Any] = [
                    "message": "Error while handling openUrl for isFileURL=\(url.isFileURL): \(error)",
                    "code": readError.code,
                    "details": readError.details,
                ]
                DispatchQueue.main.async {
                    self._channel.invokeMethod("handleError", arguments: arguments)
                }
            }
        }
    }

    private func _isInboxFile(_ url: URL) -> Bool {
        let inboxes = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).map {
            $0.resolvingSymlinksInPath().appendingPathComponent("Inbox").absoluteString
        }
        let resolvedUrl = url.resolvingSymlinksInPath().absoluteString
        return inboxes.contains { resolvedUrl.starts(with: $0) }
    }
}

@available(iOS 13.0, *)
extension SwiftFilePickerWritablePlugin: FlutterSceneLifeCycleDelegate {
    public func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions?
    ) -> Bool {
        guard let connectionOptions else {
            return false
        }

        var handled = false
        for urlContext in connectionOptions.urlContexts {
            if _handle(urlContext: urlContext) {
                handled = true
            }
        }
        for userActivity in connectionOptions.userActivities {
            if _handle(userActivity: userActivity) {
                handled = true
            }
        }
        return handled
    }

    public func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
        var handled = false
        for urlContext in URLContexts {
            if _handle(urlContext: urlContext) {
                handled = true
            }
        }
        return handled
    }

    public func scene(_ scene: UIScene, continue userActivity: NSUserActivity) -> Bool {
        return _handle(userActivity: userActivity)
    }
}

extension SwiftFilePickerWritablePlugin: FlutterStreamHandler {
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
        let deliver = {
            if let _eventSink = self._eventSink {
                _eventSink(event)
            } else {
                self._eventQueue.append(event)
            }
        }
        if Thread.isMainThread {
            deliver()
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }
    
}
