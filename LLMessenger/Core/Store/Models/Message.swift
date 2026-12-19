import GRDB
import Foundation

struct Message: Codable, FetchableRecord, MutablePersistableRecord, Sendable {
    var id: Int64?
    var briefId: Int64?
    var service: String
    var conversationId: String
    var conversationName: String?  // resolved display name (e.g. group title, contact name)
    var messageId: String       // native service ID — unique per (service, conversationId, messageId)
    var sender: String
    var text: String
    var timestamp: Date
    var isSent: Bool

    struct Identity: Hashable {
        let service: String
        let conversationId: String
        let messageId: String
    }

    var identity: Identity {
        Identity(service: service, conversationId: conversationId, messageId: messageId)
    }

    static let databaseTableName = "messages"

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
