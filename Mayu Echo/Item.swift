//
//  Item.swift
//  Mayu Echo
//
//  Created by Vasanth on 06/05/26.
//

import Foundation
import SwiftData

@Model
final class Item {
    var timestamp: Date
    var title: String = "Untitled"
    var isProject: Bool = false
    /// Only chats can be pinned. The default lets chats saved by older versions still load.
    var isPinned: Bool = false
    var projectPath: String?
    var parentProjectPath: String?
    var projectBookmarkData: Data?
    /// The model this chat uses, or for a project, the one its new chats start with. Nil
    /// follows the model chosen most recently.
    var modelID: String?
    /// This chat's Intelligence level, or for a project, the one its new chats start with.
    /// Nil follows the one chosen most recently.
    var intelligence: String?
    /// This chat's mode, or for a project, the one its new chats start with. Nil follows the
    /// one chosen most recently.
    var agentMode: String?
    /// Only chats outside projects can be in a folder.
    var folder: ChatFolder?
    @Relationship(deleteRule: .cascade, inverse: \ChatMessageRecord.chat)
    var messages: [ChatMessageRecord] = []
    
    init(
        timestamp: Date,
        title: String,
        isProject: Bool = false,
        projectPath: String? = nil,
        parentProjectPath: String? = nil,
        projectBookmarkData: Data? = nil
    ) {
        self.timestamp = timestamp
        self.title = title
        self.isProject = isProject
        self.projectPath = projectPath
        self.parentProjectPath = parentProjectPath
        self.projectBookmarkData = projectBookmarkData
    }
}

extension Item {
    /// Saves new permission to use a project's folder on the project and every chat in it.
    static func setBookmark(_ bookmark: Data, forProjectAt path: String, in items: [Item]) {
        for item in items where item.projectPath == path || item.parentProjectPath == path {
            item.projectBookmarkData = bookmark
        }
    }
}
