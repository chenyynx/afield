import AfieldClientCore
import AfieldData
import Foundation

/// Directory listing over `afield.v1.Device/fs_list` for the frozen directory
/// pickers/home resolution that only need to browse folders. File preview and
/// full file mutations stay on the legacy workspace-files service until the v1
/// file slice lands.
nonisolated final class DeviceFilesV1Service: Sendable {
    let runtime: V1SessionRuntime

    init(runtime: V1SessionRuntime) {
        self.runtime = runtime
    }

    func directory(
        connectorId: V2ConnectorID,
        root: String,
        path: String
    ) async throws -> V2WorkspaceDirectory {
        let root = root.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let dirPath: String
        if rawPath.isEmpty || rawPath == "." {
            dirPath = root.isEmpty ? "~" : root
        } else if rawPath.hasPrefix("~") || rawPath.hasPrefix("/")
                    || ProjectWorkspacePath.windowsAnchor(rawPath) != nil {
            dirPath = rawPath
        } else if root.isEmpty {
            dirPath = rawPath
        } else if root == "~" {
            dirPath = "~/" + rawPath
        } else if root.hasSuffix("/") || root.hasSuffix("\\") {
            dirPath = root + rawPath
        } else {
            dirPath = root + "/" + rawPath
        }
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
            let message = ControlDeviceError(error).message
            throw V2BusinessError.workspaceFilesUnavailable(
                message: message.isEmpty
                    ? String(localized: "The workspace directory is unavailable.")
                    : message
            )
        }
    }
}
