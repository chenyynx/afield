import AfieldClientCore
import AfieldData
import Foundation

/// File operations over the v1 `afield.v1.Device` tunnel. Covers directory
/// listing plus the workspace file data plane (read/write/download/walk/
/// mkdir/move/trash/delete/upload) that previously used legacy `/api/v2`
/// connector routes.
nonisolated final class DeviceFilesV1Service: Sendable {
    let runtime: V1SessionRuntime

    private static let readTextByteCap = 4 * 1024 * 1024
    private static let readChunkBytes = 5 * 1024 * 1024

    init(runtime: V1SessionRuntime) {
        self.runtime = runtime
    }

    // MARK: - Directory / read

    func directory(
        connectorId: V2ConnectorID,
        root: String,
        path: String
    ) async throws -> V2WorkspaceDirectory {
        let dirPath = devicePath(root: root, path: path)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let response = try await client.fsList(dirPath: dirPath, showHidden: false)
            return V2WorkspaceDirectory(
                path: response.path,
                entries: response.entries.map { entry in
                    V2WorkspaceEntry(
                        name: entry.name,
                        path: entry.path,
                        type: entry.isDir ? "directory" : "file",
                        size: entry.sizeBytes,
                        modifiedAt: entry.mtime
                    )
                },
                truncated: response.truncated,
                targetPath: nil,
                targetType: nil
            )
        } catch {
            throw mappedError(error)
        }
    }

    func readText(
        connectorId: V2ConnectorID,
        root: String,
        path: String,
        maxBytes: Int
    ) async throws -> V2WorkspaceTextResponse {
        let target = devicePath(root: root, path: path)
        let cap = min(max(maxBytes, 1), Self.readTextByteCap)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let stat = try await client.fsStat(filePath: target, includeSha256: true)
            let response = try await client.fsRead(filePath: target, maxBytes: cap, offsetBytes: nil)
            let binary = response.encoding == "base64"
            return V2WorkspaceTextResponse(
                path: response.path,
                name: stat.name,
                size: response.sizeBytes,
                sha256: stat.sha256 ?? "",
                encoding: "utf8",
                content: binary ? "" : response.content,
                truncated: response.truncated,
                binary: binary,
                serverTime: Date().ISO8601Format()
            )
        } catch {
            throw mappedError(error)
        }
    }

    // MARK: - Writes / mutations

    func writeText(
        connectorId: V2ConnectorID,
        root: String,
        path: String,
        content: String,
        ifMatch: String?
    ) async throws -> V2WorkspaceWriteResult {
        let target = devicePath(root: root, path: path)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let response = try await client.fsWrite(
                filePath: target,
                content: content,
                encoding: "utf8",
                ifMatch: ifMatch
            )
            return V2WorkspaceWriteResult(
                path: response.path,
                encoding: "utf8",
                bytesWritten: response.sizeBytes,
                sha256: response.sha256
            )
        } catch {
            throw mappedError(error)
        }
    }

    func makeDirectory(
        connectorId: V2ConnectorID,
        root: String,
        path: String
    ) async throws -> V2WorkspacePathResult {
        let target = devicePath(root: root, path: path)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let response = try await client.fsMkdir(path: target)
            return V2WorkspacePathResult(
                path: response.path,
                previousPath: nil,
                relativePath: nil,
                batch: nil,
                deleted: nil
            )
        } catch {
            throw mappedError(error)
        }
    }

    func move(
        connectorId: V2ConnectorID,
        root: String,
        path: String,
        destination: String
    ) async throws -> V2WorkspacePathResult {
        let source = devicePath(root: root, path: path)
        let target = devicePath(root: root, path: destination)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let response = try await client.fsMove(path: source, destination: target)
            return V2WorkspacePathResult(
                path: response.path,
                previousPath: response.previousPath,
                relativePath: nil,
                batch: nil,
                deleted: nil
            )
        } catch {
            throw mappedError(error)
        }
    }

    func trash(
        connectorId: V2ConnectorID,
        root: String,
        path: String
    ) async throws -> V2WorkspacePathResult {
        let rootPath = devicePath(root: root, path: ".")
        let target = devicePath(root: root, path: path)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let response = try await client.fsTrash(root: rootPath, path: target)
            return V2WorkspacePathResult(
                path: response.path,
                previousPath: response.previousPath,
                relativePath: response.relativePath,
                batch: response.batch,
                deleted: nil
            )
        } catch {
            throw mappedError(error)
        }
    }

    func delete(
        connectorId: V2ConnectorID,
        root: String,
        path: String
    ) async throws -> V2WorkspacePathResult {
        let target = devicePath(root: root, path: path)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let response = try await client.fsDelete(path: target)
            return V2WorkspacePathResult(
                path: response.path,
                previousPath: nil,
                relativePath: nil,
                batch: nil,
                deleted: response.deleted
            )
        } catch {
            throw mappedError(error)
        }
    }

    func upload(
        connectorId: V2ConnectorID,
        root: String,
        path: String,
        offset: Int,
        dataBase64: String,
        eof: Bool,
        overwrite: Bool
    ) async throws -> V2WorkspaceUploadResult {
        let target = devicePath(root: root, path: path)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let response = try await client.fsUpload(
                path: target,
                offsetBytes: offset,
                dataBase64: dataBase64,
                eof: eof,
                overwrite: overwrite
            )
            return V2WorkspaceUploadResult(
                path: response.path,
                size: response.sizeBytes,
                done: response.done
            )
        } catch {
            throw mappedError(error)
        }
    }

    // MARK: - Walk

    func walk(
        connectorId: V2ConnectorID,
        root: String,
        path: String,
        extensions: [String]?,
        includeLinks: Bool,
        includeDirs: Bool,
        skipHidden: Bool,
        maxFiles: Int
    ) async throws -> V2WorkspaceWalkResult {
        let target = devicePath(root: root, path: path)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let response = try await client.fsWalk(
                path: target,
                extensions: extensions,
                maxFiles: maxFiles,
                skipHidden: skipHidden,
                includeLinks: includeLinks,
                includeDirs: includeDirs
            )
            return V2WorkspaceWalkResult(
                path: response.path,
                files: response.files.map { file in
                    V2WorkspaceWalkFile(
                        path: file.path,
                        relativePath: file.relativePath,
                        name: file.name,
                        size: file.sizeBytes,
                        modifiedMs: Int64(file.modifiedMs),
                        links: file.links
                    )
                },
                truncated: response.truncated,
                dirs: response.dirs.map { dirs in
                    dirs.map { dir in
                        V2WorkspaceWalkDir(path: dir.path, relativePath: dir.relativePath)
                    }
                }
            )
        } catch {
            throw mappedError(error)
        }
    }

    // MARK: - Download

    func download(
        connectorId: V2ConnectorID,
        root: String,
        fileName: String,
        path: String
    ) async throws -> WorkspaceDownloadedFile {
        let target = devicePath(root: root, path: path)
        let temporary: URL
        let resolvedName: String
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let stat = try await client.fsStat(filePath: target)
            guard stat.isFile else { throw V2BusinessError.workspaceEntryNotPreviewable }
            temporary = try await downloadTemporaryFile(
                client: client,
                path: target,
                size: stat.sizeBytes
            )
            resolvedName = fileName.isEmpty ? stat.name : fileName
        } catch {
            throw mappedError(error)
        }
        do {
            try Task.checkCancellation()
            return try WorkspaceDownloadedFile(moving: temporary, name: resolvedName)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// Full bytes of a device file (attachment originals) assembled from
    /// chunked `fs_read` calls.
    func downloadData(connectorId: V2ConnectorID, path: String) async throws -> Data {
        let target = devicePath(root: "", path: path)
        do {
            let client = try await runtime.pool.deviceClient(for: connectorId)
            let stat = try await client.fsStat(filePath: target)
            guard stat.isFile else { throw V2BusinessError.workspaceEntryNotPreviewable }
            var data = Data()
            data.reserveCapacity(stat.sizeBytes)
            var offset = 0
            while offset < stat.sizeBytes {
                try Task.checkCancellation()
                let chunk = try await client.fsRead(
                    filePath: target,
                    maxBytes: Self.readChunkBytes,
                    offsetBytes: offset
                )
                guard chunk.bytesRead > 0 || chunk.eof else { throw HTTPError.invalidResponse }
                data.append(try Self.decodeChunk(chunk))
                offset += chunk.bytesRead
                if chunk.eof { break }
            }
            return data
        } catch {
            throw mappedError(error)
        }
    }

    private func downloadTemporaryFile(
        client: DeviceClient,
        path: String,
        size: Int
    ) async throws -> URL {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("afield-v1-download-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw V2BusinessError.workspaceFilesUnavailable(
                message: String(localized: "The file could not be downloaded.")
            )
        }
        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(at: temporary) } }
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            var offset = 0
            while offset < size {
                try Task.checkCancellation()
                let chunk = try await client.fsRead(
                    filePath: path,
                    maxBytes: Self.readChunkBytes,
                    offsetBytes: offset
                )
                guard chunk.bytesRead > 0 || chunk.eof else { throw HTTPError.invalidResponse }
                try handle.write(contentsOf: try Self.decodeChunk(chunk))
                offset += chunk.bytesRead
                if chunk.eof { break }
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: temporary.path)
        let written = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        guard written == Int64(size) else {
            throw HTTPError.decoding(message: String(localized: "文件下载不完整，请重新下载。"))
        }
        succeeded = true
        return temporary
    }

    private static func decodeChunk(_ chunk: FsReadResponse) throws -> Data {
        if chunk.encoding == "base64" {
            guard let data = Data(base64Encoded: chunk.content) else {
                throw HTTPError.decoding(
                    message: String(localized: "The attachment content is not valid Base64 data.")
                )
            }
            return data
        }
        return Data(chunk.content.utf8)
    }

    // MARK: - Helpers

    /// Resolves an absolute device path from the legacy `root` + workspace
    /// relative `path` pair (same rules as directory listing).
    func devicePath(root rawRoot: String, path rawPath: String) -> String {
        let root = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty || path == "." {
            return root.isEmpty ? "~" : root
        }
        if path.hasPrefix("~") || path.hasPrefix("/")
            || ProjectWorkspacePath.windowsAnchor(path) != nil {
            return path
        }
        if root.isEmpty { return path }
        if root == "~" { return "~/" + path }
        if root.hasSuffix("/") || root.hasSuffix("\\") { return root + path }
        return root + "/" + path
    }

    private func mappedError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if let failure = error as? V2BusinessError { return failure }
        if let failure = error as? V2RuntimeError { return failure }
        if let failure = error as? HTTPError { return failure }
        let device = ControlDeviceError(error)
        if device.reason == "stale" || device.code == "stale" {
            return V2RuntimeError(code: "stale", message: device.message)
        }
        if device.reason == "already_exists" || device.code == "already_exists" {
            return V2RuntimeError(code: "FileExistsError", message: device.message)
        }
        return V2BusinessError.workspaceFilesUnavailable(
            message: device.message.isEmpty
                ? String(localized: "The workspace directory is unavailable.")
                : device.message
        )
    }
}
