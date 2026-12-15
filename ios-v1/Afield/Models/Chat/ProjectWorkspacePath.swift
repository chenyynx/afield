import Foundation

struct ProjectReuseRequired: LocalizedError {
    let project: V2Project
    var errorDescription: String? { String(localized: "这个目录已属于项目「\(project.name)」。") }
}
