import Cocoa
import FileProvider
import FlutterMacOS
import UniformTypeIdentifiers

enum FilePickerError: Error {
    case readError(message: String)
    case invalidArguments(message: String)
}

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

public class FilePickerWritablePlugin: NSObject, FlutterPlugin {
    private static let directoryChildIdentifierPrefix = "fpw_dir_child_v1:"
    private static let icloudDownloadStallTimeoutSeconds: TimeInterval = 60.0
    private static let icloudDownloadMaxTotalWaitSeconds: TimeInterval = 1800.0
    private static let icloudDownloadPollIntervalSeconds: TimeInterval = 0.25
    private static let icloudDownloadReKickIntervalSeconds: TimeInterval = 5.0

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

    public static func register(with registrar: FlutterPluginRegistrar) {
        _ = FilePickerWritablePlugin(with: registrar)
    }
    
    private let channel: FlutterMethodChannel
    private let eventChannel: FlutterEventChannel
    private var _eventSink: FlutterEventSink? = nil
    private var _eventQueue: [[String: String]] = []
    private var isInitialized = false
    private var _initOpen: (url: URL, persistable: Bool)?
    private let _securityScopeLock = NSLock()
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
    
    private static func _base64UrlEncode(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func _base64UrlDecode(_ string: String) -> Data? {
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

    private func _preKickUbiquitousDownloads(dirBookmark: Data, fileNames: [String]) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else {
                return
            }
            var isStale = false
            guard let folderUrl = try? URL(
                resolvingBookmarkData: dirBookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) else {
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
                        try? handle.close()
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
            code = Self._readErrorCode(nsError)
                ?? nestedError.flatMap { Self._readErrorCode($0) }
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

    func readFile(identifier: String, result: @escaping FlutterResult) {
        guard let parsed = Self._parseIdentifier(identifier) else {
            Self._finishOnMain(result, FlutterError(code: "InvalidDataError", message: "Unable to decode bookmark.", details: nil))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                Self._finishOnMain(result, FlutterError(code: "FILE_READ_FAILED", message: "Plugin instance was deallocated.", details: nil))
                return
            }
            switch parsed {
            case .fileBookmark(let bookmark):
                var isStale: Bool = false
                let url: URL
                do {
                    url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
                } catch {
                    let readError = self._readErrorInfo(error: error, stage: "resolveBookmark", url: nil, isStale: nil, startedAccessing: nil)
                    self.logError("readFile failed to resolve bookmark: \(readError.code) \(readError.details)")
                    Self._finishOnMain(result, FlutterError(code: readError.code, message: readError.message, details: readError.details))
                    return
                }
                self.logDebug("url: \(url) / isStale: \(isStale)")
                let securityScope = url.startAccessingSecurityScopedResource()
                var retainedScope = false
                defer {
                    if securityScope && !retainedScope {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                if !securityScope {
                    self.logDebug("Warning: startAccessingSecurityScopedResource is false for \(url).")
                }
                do {
                    try self._warmUpReadableFile(url: url)
                    let refreshedBookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                    let returnedIdentifier = refreshedBookmark.base64EncodedString()
                    if securityScope {
                        self._retainSecurityScope(identifier: returnedIdentifier, url: url)
                        retainedScope = true
                    }
                    let info = self._fileInfoResult(tempFile: url, originalURL: url, identifier: returnedIdentifier, persistable: true)
                    Self._finishOnMain(result, info)
                } catch {
                    let preparationError = ReadPreparationError(underlying: error, startedAccessing: securityScope)
                    let readError = self._readErrorInfo(error: preparationError, stage: "read", url: url, isStale: isStale, startedAccessing: securityScope)
                    self.logError("readFile failed: \(readError.code) \(readError.details)")
                    Self._finishOnMain(result, FlutterError(code: readError.code, message: readError.message, details: readError.details))
                }
            case .directoryChild(let dirBookmark, let relPath):
                var isStale: Bool = false
                let folderUrl: URL
                do {
                    folderUrl = try URL(resolvingBookmarkData: dirBookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
                } catch {
                    let readError = self._readErrorInfo(error: error, stage: "resolveBookmark", url: nil, isStale: nil, startedAccessing: nil)
                    self.logError("readFile failed to resolve directory bookmark: \(readError.code) \(readError.details)")
                    Self._finishOnMain(result, FlutterError(code: readError.code, message: readError.message, details: readError.details))
                    return
                }
                self.logDebug("folderUrl: \(folderUrl) / relPath: \(relPath) / isStale: \(isStale)")
                let startedAccessing = folderUrl.startAccessingSecurityScopedResource()
                var retainedScope = false
                defer {
                    if startedAccessing && !retainedScope {
                        folderUrl.stopAccessingSecurityScopedResource()
                    }
                }
                if !startedAccessing {
                    self.logDebug("Warning: startAccessingSecurityScopedResource is false for \(folderUrl).")
                }
                let childUrl = folderUrl.appendingPathComponent(relPath, isDirectory: false)
                guard Self._isDirectChild(childUrl, of: folderUrl) else {
                    Self._finishOnMain(result, FlutterError(code: "InvalidDataError", message: "Invalid relative path in directory bookmark.", details: nil))
                    return
                }
                do {
                    try self._warmUpReadableFile(url: childUrl)
                    let returnedIdentifier: String
                    if isStale {
                        let refreshedDirBookmark = try folderUrl.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                        returnedIdentifier = try Self._encodeDirectoryChildIdentifier(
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

    func closeFile(identifier: String, result: @escaping FlutterResult) throws {
        guard let parsed = Self._parseIdentifier(identifier) else {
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
        case .directoryChild(let dirBookmark, let relPath):
            if let activeFolderUrl = _releaseSecurityScope(identifier: identifier) {
                let childUrl = activeFolderUrl.appendingPathComponent(relPath, isDirectory: false)
                result(_fileInfoResult(tempFile: childUrl, originalURL: childUrl, identifier: identifier))
                return
            }
            var isStale: Bool = false
            let folderUrl = try URL(resolvingBookmarkData: dirBookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
            logDebug("folderUrl: \(folderUrl) / relPath: \(relPath) / isStale: \(isStale)")
            let childUrl = folderUrl.appendingPathComponent(relPath, isDirectory: false)
            guard Self._isDirectChild(childUrl, of: folderUrl) else {
                result(FlutterError(code: "InvalidDataError", message: "Invalid relative path in directory bookmark.", details: nil))
                return
            }
            result(_fileInfoResult(tempFile: childUrl, originalURL: childUrl, identifier: identifier))
        }
    }

    func writeFile(identifier: String, path: String, result: @escaping FlutterResult) {
        guard let parsed = Self._parseIdentifier(identifier) else {
            Self._finishOnMain(result, FlutterError(code: "FilePickerError", message: "\(FilePickerError.invalidArguments(message: "Unable to decode bookmark/identifier."))", details: nil))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                Self._finishOnMain(result, FlutterError(code: "UnknownError", message: "Plugin instance was deallocated.", details: nil))
                return
            }
            let sourceFile = URL(fileURLWithPath: path)
            do {
                switch parsed {
                case .fileBookmark(let bookmark):
                    var isStale: Bool = false
                    let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
                    self.logDebug("url: \(url) / isStale: \(isStale)")
                    try self._writeFile(path: path, destination: url)
                    let info = self._fileInfoResult(tempFile: sourceFile, originalURL: url, identifier: identifier)
                    Self._finishOnMain(result, info)
                case .directoryChild(let dirBookmark, let relPath):
                    var isStale: Bool = false
                    let folderUrl = try URL(resolvingBookmarkData: dirBookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale)
                    self.logDebug("folderUrl: \(folderUrl) / relPath: \(relPath) / isStale: \(isStale)")
                    let childUrl = folderUrl.appendingPathComponent(relPath, isDirectory: false)
                    guard Self._isDirectChild(childUrl, of: folderUrl) else {
                        throw FilePickerError.invalidArguments(message: "Invalid relative path in directory bookmark.")
                    }
                    try self._writeFile(path: path, destination: childUrl, securityScopedDestination: folderUrl)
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
        
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url {
                guard let self = self else {
                    Self._finishOnMain(result, nil)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try self._writeFile(path: path, destination: url)
                        let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                        let info = self._fileInfoResult(tempFile: url, originalURL: url, bookmark: bookmark)
                        Self._finishOnMain(result, info)
                    } catch let error {
                        Self._finishOnMain(result, FlutterError(code: "ErrorProcessingResult", message: "Error saving file to \(url): \(error)", details: nil))
                    }
                }
            } else {
                Self._finishOnMain(result, nil)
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
        
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url {
                guard let self = self else {
                    Self._finishOnMain(result, nil)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let fileInfo = try self._prepareUrlForReading(url: url, persistable: true)
                        Self._finishOnMain(result, fileInfo)
                    } catch let error {
                        let readError = self._readErrorInfo(error: error, stage: "read", url: url, isStale: nil, startedAccessing: nil)
                        var details = readError.details
                        details["reason"] = readError.code
                        self.logError("Picked file is not readable: \(readError.code) \(readError.details)")
                        Self._finishOnMain(result, FlutterError(code: "ErrorProcessingResult", message: "Error handling result url \(url): \(error)", details: details))
                    }
                }
            } else {
                Self._finishOnMain(result, nil)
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
                    Self._finishOnMain(result, nil)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let directoryResult = try self._prepareDirectoryResult(folderUrl: folderUrl)
                        Self._finishOnMain(result, directoryResult)
                    } catch let error {
                        let readError = self._readErrorInfo(error: error, stage: "read", url: folderUrl, isStale: nil, startedAccessing: nil)
                        var details = readError.details
                        details["reason"] = readError.code
                        self.logError("Picked directory is not readable: \(readError.code) \(readError.details)")
                        Self._finishOnMain(result, FlutterError(code: "ErrorProcessingResult", message: "Error handling directory url \(folderUrl): \(error)", details: details))
                    }
                }
            } else {
                Self._finishOnMain(result, nil)
            }
        }
    }

    func openFileOrDirectoryPicker(result: @escaping FlutterResult) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.isExtensionHidden = false

        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url {
                guard let self = self else {
                    Self._finishOnMain(result, nil)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let payload: [String: Any]
                        if Self._isDirectory(url: url) {
                            let dirMap = try self._prepareDirectoryResult(folderUrl: url)
                            payload = ["type": "directory", "directory": dirMap]
                        } else {
                            let fileMap = try self._prepareUrlForReading(url: url, persistable: true)
                            payload = ["type": "file", "file": fileMap]
                        }
                        Self._finishOnMain(result, payload)
                    } catch let error {
                        let readError = self._readErrorInfo(error: error, stage: "read", url: url, isStale: nil, startedAccessing: nil)
                        var details = readError.details
                        details["reason"] = readError.code
                        self.logError("Picked selection is not readable: \(readError.code) \(readError.details)")
                        Self._finishOnMain(result, FlutterError(code: "ErrorProcessingResult", message: "Error handling result url \(url): \(error)", details: details))
                    }
                }
            } else {
                Self._finishOnMain(result, nil)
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
        if !url.isFileURL {
            channel.invokeMethod("handleUri", arguments: url.absoluteString)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                return
            }
            do {
                let fileInfo = try self._prepareUrlForReading(url: url, persistable: persistable)
                DispatchQueue.main.async {
                    self.channel.invokeMethod("openFile", arguments: fileInfo)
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
                    self.channel.invokeMethod("handleError", arguments: arguments)
                }
            }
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
        do {
            try _warmUpReadableFile(url: url)
            let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            return _fileInfoResult(tempFile: url, originalURL: url, bookmark: bookmark, persistable: persistable)
        } catch {
            throw ReadPreparationError(underlying: error, startedAccessing: securityScope)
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
