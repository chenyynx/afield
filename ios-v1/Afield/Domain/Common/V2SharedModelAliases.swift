@_exported import AfieldData

// The v2 domain models live once in AfieldData so the app and the AAP mapper
// share one definition. These module-level aliases keep the app's historical
// names; the re-export makes AfieldData members visible in every app file
// under MemberImportVisibility without per-file imports.

typealias V2SessionID = AfieldData.V2SessionID
typealias V2ConnectorID = AfieldData.V2ConnectorID
typealias V2RuntimeID = AfieldData.V2RuntimeID
typealias V2TimelineItemID = AfieldData.V2TimelineItemID
typealias V2TurnID = AfieldData.V2TurnID
typealias V2NoticeID = AfieldData.V2NoticeID
typealias V2CapabilityID = AfieldData.V2CapabilityID
typealias V2SelectionID = AfieldData.V2SelectionID
typealias V2AttachmentID = AfieldData.V2AttachmentID

typealias V2ConnectorPresence = AfieldData.V2ConnectorPresence
typealias V2SessionMeta = AfieldData.V2SessionMeta
typealias V2Project = AfieldData.V2Project
typealias V2ProjectSessionCounts = AfieldData.V2ProjectSessionCounts
typealias ProjectWorkspacePath = AfieldData.ProjectWorkspacePath

typealias V2TimelineItemType = AfieldData.V2TimelineItemType
typealias V2TimelineItemStatus = AfieldData.V2TimelineItemStatus
typealias V2MessageRole = AfieldData.V2MessageRole
typealias V2TimelineItem = AfieldData.V2TimelineItem
typealias V2TimelineItemContent = AfieldData.V2TimelineItemContent
typealias V2AttachmentContent = AfieldData.V2AttachmentContent
typealias V2MessageContent = AfieldData.V2MessageContent
typealias V2MessageUsage = AfieldData.V2MessageUsage
typealias V2ReasoningContent = AfieldData.V2ReasoningContent
typealias V2ToolContent = AfieldData.V2ToolContent
typealias V2FileChangeContent = AfieldData.V2FileChangeContent
typealias V2MarkerContent = AfieldData.V2MarkerContent
typealias V2ArtifactContent = AfieldData.V2ArtifactContent

typealias V2TimelineSnapshot = AfieldData.V2TimelineSnapshot
typealias V2Approval = AfieldData.V2Approval
typealias V2SessionSnapshot = AfieldData.V2SessionSnapshot
typealias LossyElements<Element: Decodable> = AfieldData.LossyElements<Element>

typealias V2RuntimeStatus = AfieldData.V2RuntimeStatus
typealias V2RuntimeSelectionScope = AfieldData.V2RuntimeSelectionScope
typealias V2RuntimeError = AfieldData.V2RuntimeError
typealias V2RuntimeState = AfieldData.V2RuntimeState

typealias V2RuntimeNoticeStatus = AfieldData.V2RuntimeNoticeStatus
typealias V2RuntimeNoticeBlocking = AfieldData.V2RuntimeNoticeBlocking
typealias V2RuntimeNoticeActionInput = AfieldData.V2RuntimeNoticeActionInput
typealias V2RuntimeNoticeAction = AfieldData.V2RuntimeNoticeAction
typealias V2RuntimeNotice = AfieldData.V2RuntimeNotice

typealias V2CapabilityScope = AfieldData.V2CapabilityScope
typealias V2RuntimeCapability = AfieldData.V2RuntimeCapability
typealias V2RuntimeCapabilitySnapshot = AfieldData.V2RuntimeCapabilitySnapshot

typealias V2ContextUsageCategory = AfieldData.V2ContextUsageCategory
typealias V2ContextUsageMcpTool = AfieldData.V2ContextUsageMcpTool
typealias V2ContextUsageMemoryFile = AfieldData.V2ContextUsageMemoryFile
typealias V2ContextUsageAgent = AfieldData.V2ContextUsageAgent
typealias V2ContextUsageSkill = AfieldData.V2ContextUsageSkill
typealias V2ContextUsage = AfieldData.V2ContextUsage

typealias V2ActiveAgentCard = AfieldData.V2ActiveAgentCard
