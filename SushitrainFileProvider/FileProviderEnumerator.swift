// Copyright (C) 2024 Tommy van der Vorst
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.
import FileProvider
import Foundation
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

extension SushitrainListOfStrings {
    public func asArray() -> [String] {
        var data: [String] = []
        for idx in 0..<self.count() {
            data.append(self.item(at: idx))
        }
        return data
    }

    static func from(_ array: [String]) -> SushitrainListOfStrings {
        let list = SushitrainNewListOfStrings()!
        for item in array {
            list.append(item)
        }
        return list
    }
}

class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let fpExtension: FileProviderExtension
    private let containerItemIdentifier: NSFileProviderItemIdentifier
    
    init(fpExtension: FileProviderExtension, containerItemIdentifier: NSFileProviderItemIdentifier) {
        self.fpExtension = fpExtension
        self.containerItemIdentifier = containerItemIdentifier
    }
    
    func invalidate() {
        // Clean up any resources
    }
    
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        guard let documentsDirectory = fpExtension.documentsDirectory,
              let client = fpExtension.client else {
            observer.finishEnumerating(upTo: nil)
            return
        }
        
        // Determine folder ID and prefix
        let folderID: String?
        var prefix: String
        
        if containerItemIdentifier == .rootContainer {
            // Root container - show all folders
            folderID = nil
            prefix = ""
        } else {
            let path = FileProviderExtension.pathFromIdentifier(containerItemIdentifier, documentsDirectory: documentsDirectory)
            let components = path.split(separator: "/")
            if let firstComponent = components.first {
                folderID = String(firstComponent)
                // Get the path within the folder (everything after the folder ID)
                prefix = components.dropFirst().joined(separator: "/")
                if !prefix.isEmpty && !prefix.hasSuffix("/") {
                    prefix = prefix + "/"
                }
            } else {
                folderID = nil
                prefix = ""
            }
        }
        
        var items: [NSFileProviderItem] = []
        var localFilePaths = Set<String>()
        
        // First, enumerate local files to track what exists locally
        let containerURL: URL
        if containerItemIdentifier == .rootContainer {
            containerURL = documentsDirectory
        } else {
            let path = FileProviderExtension.pathFromIdentifier(containerItemIdentifier, documentsDirectory: documentsDirectory)
            containerURL = documentsDirectory.appendingPathComponent(path)
        }
        
        do {
            let contents = try FileManager.default.contentsOfDirectory(
                at: containerURL,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey],
                options: [.skipsHiddenFiles]
            )
            
            for url in contents {
                let relativePath = url.path.replacingOccurrences(
                    of: documentsDirectory.path + "/",
                    with: ""
                )
                localFilePaths.insert(relativePath)
                let identifier = FileProviderExtension.identifierFromPath(relativePath)
                let item = FileProviderItem(url: url, identifier: identifier)
                items.append(item)
            }
        } catch {
            // If enumeration fails, continue to global index
        }
        
        // Query global index from Syncthing to show directories and files that aren't downloaded yet
        // This enables true on-demand file access through the Files app
        if let folderID = folderID,
           let folder = client.folder(withID: folderID) {
            // Get directories from global index
            if let dirList = try? folder.list(prefix, directories: true, recurse: false) {
                for i in 0..<dirList.count() {
                    let dirName = dirList.item(at: i)
                    let fullPath = prefix + dirName
                    let relativePath = "\(folderID)/\(fullPath)"
                    
                    // Skip if we already have it locally
                    if localFilePaths.contains(relativePath) {
                        continue
                    }
                    
                    // Create a virtual directory item (doesn't exist locally yet)
                    if let entry = try? folder.getFileInformation(fullPath),
                       entry.isDirectory() {
                        let virtualURL = documentsDirectory.appendingPathComponent(relativePath)
                        let identifier = FileProviderExtension.identifierFromPath(relativePath)
                        // Create item with existsLocally: false to indicate it's not downloaded
                        let item = FileProviderItem(url: virtualURL, identifier: identifier, existsLocally: false, entry: entry)
                        items.append(item)
                    }
                }
            }
            
            // Get files from global index
            if let fileList = try? folder.list(prefix, directories: false, recurse: false) {
                for i in 0..<fileList.count() {
                    let fileName = fileList.item(at: i)
                    let fullPath = prefix + fileName
                    let relativePath = "\(folderID)/\(fullPath)"
                    
                    // Skip if we already have it locally
                    if localFilePaths.contains(relativePath) {
                        continue
                    }
                    
                    // Create a virtual file item (doesn't exist locally yet)
                    if let entry = try? folder.getFileInformation(fullPath),
                       !entry.isDirectory() && !entry.isDeleted() {
                        let virtualURL = documentsDirectory.appendingPathComponent(relativePath)
                        let identifier = FileProviderExtension.identifierFromPath(relativePath)
                        // Create item with existsLocally: false to indicate it's not downloaded
                        let item = FileProviderItem(url: virtualURL, identifier: identifier, existsLocally: false, entry: entry)
                        items.append(item)
                    }
                }
            }
        } else if containerItemIdentifier == .rootContainer {
            // At root, show all folders from global index
            let folderIDs = client.folders()?.asArray() ?? []
            for fid in folderIDs {
                let relativePath = fid
                if !localFilePaths.contains(relativePath) {
                    // Check if folder exists locally
                    let folderURL = documentsDirectory.appendingPathComponent(fid)
                    if !FileManager.default.fileExists(atPath: folderURL.path) {
                        // Create virtual folder item
                        let identifier = FileProviderExtension.identifierFromPath(relativePath)
                        let item = FileProviderItem(url: folderURL, identifier: identifier)
                        items.append(item)
                    }
                }
            }
        }
        
        observer.didEnumerate(items)
        observer.finishEnumerating(upTo: nil)
    }
    
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        // TODO: Implement change enumeration for incremental updates
        // For now, just finish immediately
        observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
    }
    
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        // Return a simple anchor for now
        let anchorData = "anchor".data(using: .utf8) ?? Data()
        completionHandler(NSFileProviderSyncAnchor(anchorData))
    }
}
