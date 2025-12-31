// Copyright (C) 2024 Tommy van der Vorst
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
import FileProvider
import Foundation
import UniformTypeIdentifiers
@preconcurrency import SushitrainCore

// Log wrapper for FileProvider extension
private final class Log {
    static func info(_ message: String) {
        SushitrainLogInfo(message)
    }
    
    static func warn(_ message: String) {
        SushitrainLogWarn(message)
    }
}

extension SushitrainDate {
    public func date() -> Date? {
        if self.unixMilliseconds() == 0 {
            return nil
        }
        return Date(timeIntervalSince1970: Double(self.unixMilliseconds()) / 1000.0)
    }
}

// Download delegate for on-demand file downloads
private class FileProviderDownloadDelegate: NSObject, SushitrainDownloadDelegateProtocol, @unchecked Sendable {
    let targetURL: URL
    let folderID: String
    let path: String
    weak var fpExtension: FileProviderExtension?
    let completionHandler: (Error?) -> Void
    private var lock = NSLock()
    private var cancelled = false
    
    init(targetURL: URL, folderID: String, path: String, fpExtension: FileProviderExtension, completionHandler: @escaping (Error?) -> Void) {
        self.targetURL = targetURL
        self.folderID = folderID
        self.path = path
        self.fpExtension = fpExtension
        self.completionHandler = completionHandler
    }
    
    func onError(_ error: String?) {
        let nsError = NSError(domain: NSFileProviderErrorDomain, code: 10000, userInfo: [NSLocalizedDescriptionKey: error ?? "Download failed"])
        completionHandler(nsError)
    }
    
    func onFinished(_ filePath: String?) {
        guard let filePath = filePath else {
            completionHandler(NSError(domain: NSFileProviderErrorDomain, code: 10000))
            return
        }
        
        // Ensure parent directory exists
        let parentURL = targetURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true, attributes: nil)
        
        // Move downloaded file to target location if needed
        if filePath != targetURL.path {
            try? FileManager.default.moveItem(atPath: filePath, toPath: targetURL.path)
        }
        
        // Select the file for sync so it receives updates from peers
        fpExtension?.selectFileForSync(url: targetURL)
        
        completionHandler(nil)
    }
    
    func onProgress(_ fraction: Double) {
        // Progress tracking can be added here if needed
    }
    
    func isCancelled() -> Bool {
        return lock.withLock { cancelled }
    }
    
    func cancel() {
        lock.withLock { cancelled = true }
    }
}

class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    var client: SushitrainClient?
    var documentsDirectory: URL?
    private var configDirectory: URL?
    private let domain: NSFileProviderDomain
    
    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
        
        Log.info("FileProvider: Extension initialized with domain: \(domain.identifier.rawValue), displayName: \(domain.displayName)")
        
        // Initialize directories
        self.configDirectory = Self.configDirectoryURL()
        self.documentsDirectory = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        
        Log.info("FileProvider: Documents directory: \(documentsDirectory?.path ?? "nil")")
        Log.info("FileProvider: Config directory: \(configDirectory?.path ?? "nil")")
        
        // Initialize Syncthing client
        guard let documentsDirectory = documentsDirectory,
              let configDirectory = configDirectory else {
            Log.warn("FileProvider: Failed to initialize directories")
            return
        }
        
        let documentsPath = documentsDirectory.path(percentEncoded: false)
        let configPath = configDirectory.path(percentEncoded: false)
        let enableLoggingToFile = UserDefaults.standard.bool(forKey: "loggingEnabled")
        
        self.client = SushitrainNewClient(configPath, documentsPath, enableLoggingToFile)
        
        // Try to load and start the client in the background
        // Note: If the main app is running, this will fail due to the lock file,
        // which is fine - the main app will handle syncing. The extension will
        // only be able to start its own client when the main app is not running.
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try self.client?.load(false)
                    try self.client?.start()
                }.value
                Log.info("FileProvider: Syncthing client started (main app not running)")
                await self.ensureSelectiveMode()
            } catch {
                Log.info("FileProvider: Could not start Syncthing client (likely main app is running): \(error.localizedDescription)")
                Log.info("FileProvider: Relying on main app for background sync")
            }
        }
    }
    
    func invalidate() {
        // Cleanup resources
        client = nil
    }
    
    // MARK: - Helper Methods
    
    static func configDirectoryURL() -> URL {
        // Use the same logic as the main app
        #if os(macOS)
            var configDirectory: URL
            var isStale = false
            if let configDirectoryBookmark = UserDefaults.standard.data(forKey: "configDirectoryBookmark"),
               let cd = try? URL(
                   resolvingBookmarkData: configDirectoryBookmark, options: [.withSecurityScope],
                   bookmarkDataIsStale: &isStale),
               cd.startAccessingSecurityScopedResource()
            {
                configDirectory = cd
                if isStale {
                    if let bookmarkData = try? cd.bookmarkData(options: [.withSecurityScope]) {
                        UserDefaults.standard.setValue(bookmarkData, forKey: "configDirectoryBookmark")
                    }
                }
            } else {
                configDirectory = try! FileManager.default.url(
                    for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
                    create: true)
            }
        #else
            let configDirectory = try! FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
                create: true)
        #endif
        
        return configDirectory
    }
    
    private func ensureSelectiveMode() async {
        guard let client = client else { return }
        guard let folders = client.folders() else { return }
        
        let folderIDs = folders.asArray()
        for folderID in folderIDs {
            guard let folder = client.folder(withID: folderID) else { continue }
            
            // Check if folder is already in selective mode
            if !folder.isSelective() {
                do {
                    try folder.setSelective(true)
                    Log.info("FileProvider: Set folder \(folderID) to selective mode")
                } catch {
                    Log.warn("FileProvider: Failed to set folder \(folderID) to selective mode: \(error.localizedDescription)")
                }
            }
        }
    }
    
    func selectFileForSync(url: URL) {
        guard let (folderID, path) = getFolderAndPath(for: url),
              let folder = client?.folder(withID: folderID) else {
            return
        }
        
        Task {
            do {
                try folder.setLocalFileExplicitlySelected(path, toggle: true)
                Log.info("FileProvider: Selected file \(path) in folder \(folderID) for sync")
            } catch {
                Log.warn("FileProvider: Failed to select file \(path) in folder \(folderID): \(error.localizedDescription)")
            }
        }
    }
    
    private func ensureFileIsSelectedForSync(url: URL) {
        guard let (folderID, path) = getFolderAndPath(for: url),
              let folder = client?.folder(withID: folderID) else {
            return
        }
        
        // Check if file is already selected
        if let entry = try? folder.getFileInformation(path),
           entry.isLocallyPresent() {
            // File exists locally - ensure it's selected for sync
            Task {
                do {
                    try folder.setLocalFileExplicitlySelected(path, toggle: true)
                    Log.info("FileProvider: Selected existing file \(path) in folder \(folderID) for sync")
                } catch {
                    Log.warn("FileProvider: Failed to select file \(path) for sync: \(error.localizedDescription)")
                }
            }
        }
    }
    
    private func getFolderAndPath(for url: URL) -> (folderID: String, path: String)? {
        guard let documentsDirectory = documentsDirectory else { return nil }
        
        let documentsPath = documentsDirectory.path
        let fullPath = url.path
        
        guard fullPath.hasPrefix(documentsPath) else { return nil }
        
        let relativePath = String(fullPath.dropFirst(documentsPath.count + 1))
        let components = relativePath.split(separator: "/")
        
        guard let firstComponent = components.first else { return nil }
        
        let folderID = String(firstComponent)
        let path = components.dropFirst().joined(separator: "/")
        
        return (folderID: folderID, path: path)
    }
    
    private func downloadFileOnDemand(url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let client = client,
              let (folderID, path) = getFolderAndPath(for: url) else {
            completionHandler(NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.notAuthenticated.rawValue))
            return
        }
        
        guard let folder = client.folder(withID: folderID) else {
            completionHandler(NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue))
            return
        }
        
        // Get file information from the global index
        guard let entry = try? folder.getFileInformation(path),
              let downloadable = entry as? SushitrainDownloadableProtocol else {
            completionHandler(NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue))
            return
        }
        
        // Ensure parent directory exists
        let parentURL = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true, attributes: nil)
        
        // Create download delegate that will mark the file as selected after download
        let downloadDelegate = FileProviderDownloadDelegate(
            targetURL: url,
            folderID: folderID,
            path: path,
            fpExtension: self,
            completionHandler: completionHandler
        )
        
        // Start download
        downloadable.download(url.path(percentEncoded: false), delegate: downloadDelegate)
        Log.info("FileProvider: Started on-demand download for \(path) in folder \(folderID)")
    }
    
    static func pathFromIdentifier(_ identifier: NSFileProviderItemIdentifier, documentsDirectory: URL) -> String {
        if identifier == .rootContainer {
            return ""
        }
        
        // Decode the identifier to get the path
        // Identifiers are base64 encoded paths relative to documentsDirectory
        if let data = Data(base64Encoded: identifier.rawValue),
           let path = String(data: data, encoding: .utf8) {
            return path
        }
        
        // Fallback: try to decode as direct path
        return identifier.rawValue
    }
    
    static func identifierFromPath(_ path: String) -> NSFileProviderItemIdentifier {
        if path.isEmpty {
            return .rootContainer
        }
        
        // Encode the path as base64 for the identifier
        if let data = path.data(using: .utf8) {
            return NSFileProviderItemIdentifier(rawValue: data.base64EncodedString())
        }
        
        return NSFileProviderItemIdentifier(rawValue: path)
    }
    
    // MARK: - NSFileProviderReplicatedExtension
    
    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        guard let documentsDirectory = documentsDirectory else {
            completionHandler(nil, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.notAuthenticated.rawValue))
            return Progress()
        }
        
        let path = Self.pathFromIdentifier(identifier, documentsDirectory: documentsDirectory)
        let url = documentsDirectory.appendingPathComponent(path)
        
        let item = FileProviderItem(url: url, identifier: identifier, existsLocally: nil, entry: nil)
        completionHandler(item, nil)
        return Progress()
    }
    
    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?, request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        guard let documentsDirectory = documentsDirectory else {
            completionHandler(nil, nil, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.notAuthenticated.rawValue))
            return Progress()
        }
        
        let path = Self.pathFromIdentifier(itemIdentifier, documentsDirectory: documentsDirectory)
        let url = documentsDirectory.appendingPathComponent(path)
        
        // Check if file exists locally
        if FileManager.default.fileExists(atPath: url.path) {
            // File exists locally - ensure it's selected for sync so it stays up to date
            ensureFileIsSelectedForSync(url: url)
            completionHandler(url, nil, nil)
            return Progress()
        }
        
        // Check if this should be a directory based on the global index
        if let (folderID, path) = getFolderAndPath(for: url),
           let folder = client?.folder(withID: folderID),
           let entry = try? folder.getFileInformation(path),
           entry.isDirectory() {
            // It's a directory in the global index - create it locally
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
                Log.info("FileProvider: Created directory on demand: \(path) in folder \(folderID)")
                completionHandler(url, nil, nil)
                return Progress()
            } catch {
                Log.warn("FileProvider: Failed to create directory \(path): \(error.localizedDescription)")
                completionHandler(nil, nil, error)
                return Progress()
            }
        }
        
        // File doesn't exist locally - download it on-demand
        let progress = Progress(totalUnitCount: 100)
        downloadFileOnDemand(url: url) { error in
            if let error = error {
                completionHandler(nil, nil, error)
            } else {
                completionHandler(url, nil, nil)
            }
        }
        return progress
    }
    
    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?, options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        guard let documentsDirectory = documentsDirectory else {
            completionHandler(nil, [], false, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.notAuthenticated.rawValue))
            return Progress()
        }
        
        let parentPath = Self.pathFromIdentifier(itemTemplate.parentItemIdentifier, documentsDirectory: documentsDirectory)
        let parentURL = documentsDirectory.appendingPathComponent(parentPath)
        let newItemURL = parentURL.appendingPathComponent(itemTemplate.filename)
        
        do {
            if let contentsURL = url {
                // File is being created with contents
                try FileManager.default.copyItem(at: contentsURL, to: newItemURL)
            } else if itemTemplate.typeIdentifier == "public.folder" {
                // Directory is being created
                try FileManager.default.createDirectory(at: newItemURL, withIntermediateDirectories: true, attributes: nil)
            } else {
                // Empty file
                FileManager.default.createFile(atPath: newItemURL.path, contents: nil, attributes: nil)
            }
            
            // Select the file for sync so it uploads to peers
            selectFileForSync(url: newItemURL)
            
            // Trigger rescan of the folder
            if let (folderID, _) = getFolderAndPath(for: newItemURL),
               let folder = client?.folder(withID: folderID) {
                Task {
                    try? folder.rescanSubdirectory("")
                }
            }
            
            let identifier = Self.identifierFromPath(String(newItemURL.path.dropFirst(documentsDirectory.path.count + 1)))
            let item = FileProviderItem(url: newItemURL, identifier: identifier)
            completionHandler(item, [], false, nil)
        } catch {
            completionHandler(nil, [], false, error)
        }
        
        return Progress()
    }
    
    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields, contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        guard let documentsDirectory = documentsDirectory else {
            completionHandler(nil, [], false, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.notAuthenticated.rawValue))
            return Progress()
        }
        
        let path = Self.pathFromIdentifier(item.itemIdentifier, documentsDirectory: documentsDirectory)
        let url = documentsDirectory.appendingPathComponent(path)
        
        do {
            if let newContents = newContents {
                // Replace file contents
                try FileManager.default.removeItem(at: url)
                try FileManager.default.copyItem(at: newContents, to: url)
            }
            
            // Select the file for sync so changes upload to peers
            selectFileForSync(url: url)
            
            // Trigger rescan of the folder
            if let (folderID, _) = getFolderAndPath(for: url),
               let folder = client?.folder(withID: folderID) {
                Task {
                    try? folder.rescanSubdirectory("")
                }
            }
            
            let updatedItem = FileProviderItem(url: url, identifier: item.itemIdentifier)
            completionHandler(updatedItem, [], false, nil)
        } catch {
            completionHandler(nil, [], false, error)
        }
        
        return Progress()
    }
    
    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion, options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest, completionHandler: @escaping (Error?) -> Void) -> Progress {
        guard let documentsDirectory = documentsDirectory else {
            completionHandler(NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.notAuthenticated.rawValue))
            return Progress()
        }
        
        let path = Self.pathFromIdentifier(identifier, documentsDirectory: documentsDirectory)
        let url = documentsDirectory.appendingPathComponent(path)
        
        do {
            try FileManager.default.removeItem(at: url)
            
            // Trigger rescan of the folder
            if let (folderID, _) = getFolderAndPath(for: url),
               let folder = client?.folder(withID: folderID) {
                Task {
                    try? folder.rescanSubdirectory("")
                }
            }
            
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
        
        return Progress()
    }
    
    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        return FileProviderEnumerator(fpExtension: self, containerItemIdentifier: containerItemIdentifier)
    }
}

// MARK: - FileProviderItem

class FileProviderItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let itemVersion: NSFileProviderItemVersion
    let filename: String
    let typeIdentifier: String
    let capabilities: NSFileProviderItemCapabilities
    let documentSize: NSNumber?
    let creationDate: Date?
    let contentModificationDate: Date?
    let isDownloaded: Bool
    let isDownloading: Bool
    let isUploaded: Bool
    let isUploading: Bool
    
    init(url: URL, identifier: NSFileProviderItemIdentifier, existsLocally: Bool? = nil, entry: SushitrainEntry? = nil) {
        self.itemIdentifier = identifier
        self.itemVersion = NSFileProviderItemVersion(contentVersion: Data(), metadataVersion: Data())
        
        // Determine parent identifier
        let parentURL = url.deletingLastPathComponent()
        let parentPath = parentURL.path
        let documentsPath = try! FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true).path
        
        if parentPath == documentsPath {
            self.parentItemIdentifier = .rootContainer
        } else {
            let relativePath = parentPath.replacingOccurrences(of: documentsPath + "/", with: "")
            self.parentItemIdentifier = FileProviderExtension.identifierFromPath(relativePath)
        }
        
        self.filename = url.lastPathComponent
        
        // Determine type from entry if available, otherwise from file system
        let isDirectory: Bool
        if let entry = entry {
            isDirectory = entry.isDirectory()
        } else {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            isDirectory = isDir.boolValue
        }
        
        if isDirectory {
            self.typeIdentifier = "public.folder"
            self.capabilities = [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsTrashing, .allowsDeleting, .allowsAddingSubItems]
        } else {
            // Try to determine the type from the file extension
            if let uti = UTType(filenameExtension: url.pathExtension) {
                self.typeIdentifier = uti.identifier
            } else {
                self.typeIdentifier = "public.data"
            }
            self.capabilities = [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsTrashing, .allowsDeleting]
        }
        
        // Get file attributes - use entry if available, otherwise from file system
        if let entry = entry {
            self.documentSize = NSNumber(value: entry.size())
            if let modifiedAt = entry.modifiedAt() {
                self.contentModificationDate = modifiedAt.date()
            } else {
                self.contentModificationDate = nil
            }
            self.creationDate = nil // Entry doesn't provide creation date
        } else {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes?[.size] as? NSNumber {
                self.documentSize = size
            } else {
                self.documentSize = nil
            }
            self.creationDate = attributes?[.creationDate] as? Date
            self.contentModificationDate = attributes?[.modificationDate] as? Date
        }
        
        // Check if file actually exists locally
        let fileExists = existsLocally ?? FileManager.default.fileExists(atPath: url.path)
        
        // For directories, always mark as downloaded (they can be materialized on demand)
        if isDirectory {
            self.isDownloaded = true
            self.isDownloading = false
            self.isUploaded = true
            self.isUploading = false
        } else {
            // For files, check if they exist locally
            self.isDownloaded = fileExists
            self.isDownloading = false // We don't track download progress here
            
            // For virtual files (not downloaded), mark as not uploaded
            // For existing files, assume uploaded if they exist (they were created locally or already synced)
            self.isUploaded = fileExists
            self.isUploading = false
        }
    }
}
