// LLMessenger/Core/Adapters/iMessageAdapter.swift
import Foundation
import GRDB
import Contacts

// Mac absolute time epoch offset from Unix epoch (seconds between 2001-01-01 and 1970-01-01).
private let kMacEpochOffset: TimeInterval = 978_307_200

final class iMessageAdapter: MessengerAdapter, @unchecked Sendable {
    let serviceID = "imessage"
    private(set) var healthStatus: AdapterHealthResult.Status = .warning

    private let dbPath: String
    private var dbQueue: DatabaseQueue?
    private var contactNames: [String: String] = [:]  // handle id → display name

    init() {
        self.dbPath = NSHomeDirectory() + "/Library/Messages/chat.db"
    }

    init(database: DatabaseQueue) {
        self.dbPath = database.path
        self.dbQueue = database
    }

    // MARK: - MessengerAdapter

    func start() async throws {
        let messagesDir = NSHomeDirectory() + "/Library/Messages"
        let dirExists = FileManager.default.fileExists(atPath: messagesDir)
        let dbExists = FileManager.default.fileExists(atPath: dbPath)

        if dirExists && !dbExists {
            throw AdapterError.initFailed(
                "Full Disk Access not granted. Open System Settings › Privacy & Security › Full Disk Access and add LLMessenger."
            )
        } else if !dirExists {
            throw AdapterError.initFailed(
                "Messages directory not found. Ensure macOS Messages is set up."
            )
        }

        var cfg = Configuration()
        cfg.readonly = true
        do {
            dbQueue = try DatabaseQueue(path: dbPath, configuration: cfg)
        } catch {
            throw AdapterError.initFailed(
                "Cannot open Messages database — Full Disk Access may not be granted. Open System Settings › Privacy & Security › Full Disk Access and add LLMessenger."
            )
        }
        contactNames = await loadContactNames()
        healthStatus = .ok
    }

    func stop() {
        dbQueue = nil
        healthStatus = .warning
    }

    func fetch(config: FetchConfig) async throws -> AdapterFetchResult {
        guard let dbQueue else {
            throw AdapterError.initFailed("Full Disk Access not granted. Open System Settings › Privacy & Security › Full Disk Access and add LLMessenger.")
        }

        // Convert the fetch window to Mac absolute time (nanoseconds).
        let sinceNs: Int64
        let limit: Int?
        switch config.mode {
        case .byTime(let since):
            sinceNs = Int64((since.timeIntervalSince1970 - kMacEpochOffset) * 1_000_000_000)
            limit = nil
        case .byCount(let last):
            sinceNs = Int64((Date().addingTimeInterval(-7 * 86400).timeIntervalSince1970 - kMacEpochOffset) * 1_000_000_000)
            limit = last
        }

        if limit == 0 { return AdapterFetchResult(conversations: []) }

        typealias MessageRow = (chatGUID: String, displayName: String, style: Int64,
                                handleID: String, text: String, dateNs: Int64, msgRowid: Int64,
                                isFromMe: Bool)
        let rows: [MessageRow]
        rows = try await dbQueue.read { db in
            // Discover the attributed body column name (varies by macOS version).
            let allowedAttrColumns: Set<String> = ["attributedBody", "attributed_body"]
            let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(message)")
            let safeAttrCol = columns.compactMap { $0["name"] as? String }
                .first { allowedAttrColumns.contains($0) }

            let attrSelect = safeAttrCol.map { ", m.\($0) AS attr_body" } ?? ""
            let attrWhere = safeAttrCol.map { " OR m.\($0) IS NOT NULL" } ?? ""
            // The count applies to usable messages, including decoded attributed
            // bodies. Walk newest first until enough rows survive decoding.
            let order = limit == nil ? "ASC" : "DESC"
            let sql = """
                SELECT
                    c.guid        AS chat_guid,
                    COALESCE(c.display_name, '') AS display_name,
                    c.style       AS style,
                    COALESCE(h.id, '') AS handle_id,
                    m.text        AS text\(attrSelect),
                    m.date        AS date_ns,
                    m.rowid       AS msg_rowid,
                    m.is_from_me  AS is_from_me
                FROM message m
                JOIN chat_message_join cmj ON m.rowid = cmj.message_id
                JOIN chat c               ON cmj.chat_id = c.rowid
                LEFT JOIN handle h        ON m.handle_id = h.rowid
                WHERE (m.text IS NOT NULL AND m.text != ''\(attrWhere))
                  AND m.date   > ?
                ORDER BY m.date \(order), m.rowid \(order), cmj.rowid \(order)
            """
            let cursor = try Row.fetchCursor(db, sql: sql, arguments: [sinceNs])
            var accepted: [MessageRow] = []
            while let row = try cursor.next() {
                let rawText = row["text"] as? String ?? ""
                let text: String
                if !rawText.isEmpty {
                    text = rawText
                } else if let blob = row["attr_body"] as? Data {
                    text = Self.extractTextFromAttributedBody(blob) ?? ""
                } else {
                    text = ""
                }
                guard !text.isEmpty,
                      let guid  = row["chat_guid"] as? String,
                      let ns    = row["date_ns"]   as? Int64,
                      let rowid = row["msg_rowid"] as? Int64
                else { continue }
                let style: Int64 = row["style"]       ?? 45
                let name: String = row["display_name"] ?? ""
                let fromMe: Bool = (row["is_from_me"] as? Int64 ?? 0) == 1
                // For sent DM messages, m.handle_id is NULL (you're the sender).
                // Extract the recipient contact from the chat GUID instead.
                // Format: "iMessage;-;+12345678901" → "+12345678901"
                var handle: String = row["handle_id"] ?? ""
                if handle.isEmpty && fromMe && style != 43 {
                    if let range = guid.range(of: ";-;") {
                        let extracted = String(guid[range.upperBound...])
                        if !extracted.isEmpty { handle = extracted }
                    }
                }
                // Drop sent messages we can't attribute to a conversation.
                if handle.isEmpty && fromMe { continue }
                accepted.append((chatGUID: guid, displayName: name, style: style,
                                 handleID: handle, text: text, dateNs: ns, msgRowid: rowid,
                                 isFromMe: fromMe))
                if accepted.count == limit { break }
            }
            if limit != nil { accepted.reverse() }
            return accepted
        }

        let groupParticipants = try await loadGroupParticipants(db: dbQueue)
        return AdapterFetchResult(conversations: Self.group(
            rows: rows, contactNames: contactNames, groupParticipants: groupParticipants
        ))
    }

    func sendArguments(conversationID: String, text: String) async throws -> [String] {
        guard let dbQueue else {
            throw AdapterError.sendFailed("Messages database is unavailable. Cannot determine the conversation's route.")
        }

        // DM IDs are still bare handles and group IDs are still chat GUIDs. Resolve
        // against the local store at send time, independently of the fetch window.
        let route = try await dbQueue.read { db in
            try Row.fetchOne(db, sql: """
                SELECT c.guid, c.style, c.service_name, h.service AS message_service,
                       (
                           SELECT ch.service
                           FROM chat_handle_join chj
                           JOIN handle ch ON ch.rowid = chj.handle_id
                           WHERE chj.chat_id = c.rowid AND ch.id = :conversation
                           LIMIT 1
                       ) AS contact_service
                FROM chat c
                LEFT JOIN chat_message_join cmj ON cmj.chat_id = c.rowid
                LEFT JOIN message m ON m.rowid = cmj.message_id
                LEFT JOIN handle h ON h.rowid = m.handle_id
                WHERE c.guid = :conversation OR (COALESCE(c.style, 45) != 43 AND (
                    substr(c.guid, instr(c.guid, ';-;') + 3) = :conversation AND instr(c.guid, ';-;') > 0
                    OR EXISTS (
                        SELECT 1 FROM chat_handle_join chj
                        JOIN handle ch ON ch.rowid = chj.handle_id
                        WHERE chj.chat_id = c.rowid AND ch.id = :conversation
                    )
                    OR h.id = :conversation
                ))
                ORDER BY CASE WHEN m.is_from_me = 0 THEN 0 ELSE 1 END,
                         m.date DESC, m.rowid DESC, c.rowid DESC
                LIMIT 1
                """, arguments: ["conversation": conversationID]).map { row in
                    let guid: String = row["guid"]
                    let style: Int64 = row["style"] ?? 45
                    let channels: [String?] = [
                        row["service_name"], row["message_service"],
                        guid.split(separator: ";", maxSplits: 1).first.map(String.init),
                        row["contact_service"]
                    ]
                    return (guid: guid, isGroup: style == 43,
                            service: channels.compactMap(SendService.init).first)
                }
        }

        let target: String
        let sendCommand: String
        if let route, route.isGroup {
            target = route.guid
            let chats = route.service.map {
                """
                set targetService to first account whose service type = \($0.rawValue)
                set targetChats to (every chat of targetService whose id is chatID)
                """
            } ?? "set targetChats to (every chat whose id is chatID)"
            sendCommand = """
                \(chats)
                if (count of targetChats) = 0 then error "Messages group chat is unavailable."
                send msgText to item 1 of targetChats
                """
        } else {
            let service: SendService
            if let route {
                guard let resolved = route.service else {
                    throw AdapterError.sendFailed("Cannot determine the Messages service for this conversation.")
                }
                service = resolved
            } else {
                guard !conversationID.contains(";+;") else {
                    throw AdapterError.sendFailed("Messages group chat is unavailable.")
                }
                // A recipient with no local chat uses the existing new-DM default.
                service = .imessage
            }
            target = conversationID
            sendCommand = """
                set targetService to first account whose service type = \(service.rawValue)
                set targetParticipant to first participant of targetService whose handle is chatID
                send msgText to targetParticipant
                """
        }

        // Only fixed script fragments and service constants are interpolated.
        let script = """
        on run argv
            set chatID to item 1 of argv
            set msgText to item 2 of argv
            tell application "Messages"
                \(sendCommand)
            end tell
        end run
        """
        return ["-e", script, "--", target, text]
    }

    private enum SendService: String {
        case imessage = "iMessage"
        case sms = "SMS"

        init?(_ value: String?) {
            switch value?.lowercased() {
            case "imessage": self = .imessage
            case "sms", "rcs": self = .sms
            default: return nil
            }
        }
    }

    func send(conversationID: String, text: String) async throws {
        let arguments = try await sendArguments(conversationID: conversationID, text: text)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = arguments
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(data: errData, encoding: .utf8) ?? "unknown error"
            throw AdapterError.sendFailed(errMsg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func listContacts() async -> [Contact] {
        guard let dbQueue else { return [] }
        let names = contactNames
        struct ChatRow {
            let chatGUID: String
            let style: Int64
            let displayName: String
            let handleID: String
        }
        let rows: [ChatRow] = (try? await dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT DISTINCT
                    c.guid AS chat_guid,
                    c.style AS style,
                    COALESCE(c.display_name, '') AS display_name,
                    COALESCE(h.id, '') AS handle_id
                FROM chat c
                LEFT JOIN chat_handle_join chj ON c.rowid = chj.chat_id
                LEFT JOIN handle h ON chj.handle_id = h.rowid
            """).map { row in
                ChatRow(chatGUID: row["chat_guid"] ?? "",
                    style: row["style"] ?? 45,
                    displayName: row["display_name"] ?? "",
                    handleID: row["handle_id"] ?? "")
            }
        }) ?? []

        let resolve: (String) -> String? = { handle in
            if let name = names[handle] { return name }
            let digits = handle.filter { $0.isNumber }
            for len in stride(from: min(digits.count, 10), through: 7, by: -1) {
                if let name = names[String(digits.suffix(len))] { return name }
            }
            return nil
        }

        // Group by chat. Each group chat = 1 contact entry with all participants listed.
        // Each DM handle = 1 contact entry.
        var dmHandles: Set<String> = []
        var groupBuilder: [String: (display: String, handles: [String])] = [:]
        for row in rows {
            if row.style == 43 {
                if groupBuilder[row.chatGUID] == nil {
                    groupBuilder[row.chatGUID] = (display: row.displayName, handles: [])
                }
                if !row.handleID.isEmpty {
                    groupBuilder[row.chatGUID]!.handles.append(row.handleID)
                }
            } else if !row.handleID.isEmpty {
                dmHandles.insert(row.handleID)
            }
        }

        var contacts: [Contact] = []
        for handle in dmHandles {
            let name = resolve(handle) ?? handle
            contacts.append(Contact(
                id: "imessage:dm:\(handle)",
                displayName: name,
                handles: [ServiceHandle(service: serviceID, conversationId: handle, isGroup: false)]
            ))
        }
        for (guid, entry) in groupBuilder {
            let label: String
            if !entry.display.isEmpty {
                label = entry.display
            } else if !entry.handles.isEmpty {
                label = entry.handles.prefix(4).map { resolve($0) ?? $0 }.joined(separator: ", ")
            } else {
                label = "Group Chat"
            }
            contacts.append(Contact(
                id: "imessage:group:\(guid)",
                displayName: label,
                handles: [ServiceHandle(service: serviceID, conversationId: guid, isGroup: true)]
            ))
        }
        return contacts
    }

    func healthCheck() async -> AdapterHealthResult {
        let messagesDir = NSHomeDirectory() + "/Library/Messages"
        let dirExists = FileManager.default.fileExists(atPath: messagesDir)
        let dbExists = FileManager.default.fileExists(atPath: dbPath)

        if dirExists && !dbExists {
            healthStatus = .warning
            return AdapterHealthResult(
                status: .warning,
                reason: "Full Disk Access not granted — add LLMessenger in System Settings › Privacy & Security",
                retryAfter: nil
            )
        }
        let ok = dbExists && dbQueue != nil
        healthStatus = ok ? .ok : .warning
        return AdapterHealthResult(
            status: healthStatus,
            reason: ok ? nil : "Messages database not accessible",
            retryAfter: nil
        )
    }

    // MARK: - Grouping (static for testability)

    static func group(
        rows: [(chatGUID: String, displayName: String, style: Int64,
                handleID: String, text: String, dateNs: Int64, msgRowid: Int64,
                isFromMe: Bool)],
        contactNames: [String: String] = [:],
        groupParticipants: [String: [String]] = [:]
    ) -> [AdapterConversation] {
        // Suffix-based fallback: strip + and country code, match subscriber number.
        let resolve: (String) -> String? = { handle in
            if let name = contactNames[handle] { return name }
            let digits = handle.filter { $0.isNumber }
            for len in stride(from: min(digits.count, 10), through: 7, by: -1) {
                if let name = contactNames[String(digits.suffix(len))] { return name }
            }
            return nil
        }

        var accumulator = ConversationAccumulator()

        for row in rows {
            let isGroup = row.style == 43
            let convID: String
            let convName: String
            let convType: ConversationType

            if isGroup {
                convID   = row.chatGUID
                if !row.displayName.isEmpty {
                    convName = row.displayName
                } else if let handles = groupParticipants[row.chatGUID] {
                    let names = handles.prefix(4).map { resolve($0) ?? $0 }
                    convName = names.joined(separator: ", ")
                } else {
                    convName = "Group Chat"
                }
                convType = .group
            } else {
                convID   = row.handleID
                convName = resolve(row.handleID) ?? row.handleID
                convType = .dm
            }

            let senderName = row.isFromMe ? "Me" : (resolve(row.handleID) ?? row.handleID)
            let date = Date(timeIntervalSince1970: TimeInterval(row.dateNs) / 1_000_000_000 + kMacEpochOffset)
            let msg = AdapterMessage(
                id: "imsg-\(row.msgRowid)",
                sender: senderName,
                text: row.text,
                timestamp: date,
                isFromMe: row.isFromMe
            )

            accumulator.add(msg, conversationID: convID, name: convName, type: convType)
        }

        return accumulator.finish()
    }

    private func loadGroupParticipants(db: DatabaseQueue) async throws -> [String: [String]] {
        try await db.read { db in
            let sql = """
                SELECT c.guid AS chat_guid, h.id AS handle_id
                FROM chat c
                JOIN chat_handle_join chj ON c.rowid = chj.chat_id
                JOIN handle h             ON chj.handle_id = h.rowid
                WHERE c.style = 43
            """
            var result: [String: [String]] = [:]
            for row in try Row.fetchAll(db, sql: sql) {
                guard let guid = row["chat_guid"] as? String,
                      let handle = row["handle_id"] as? String else { continue }
                result[guid, default: []].append(handle)
            }
            return result
        }
    }

    // MARK: - attributed_body extraction

    static func extractTextFromAttributedBody(_ data: Data) -> String? {
        // chat.db stores attributedBody as a legacy typedstream (NSArchiver/NSUnarchiver),
        // not NSKeyedArchiver. Foundation has no modern typedstream replacement,
        // so invoke the legacy decoder dynamically without binding to its deprecated API.
        let selector = NSSelectorFromString("unarchiveObjectWithData:")
        guard let unarchiver = NSClassFromString("NSUnarchiver") as? NSObject.Type,
              unarchiver.responds(to: selector),
              let obj = unarchiver.perform(selector, with: data)?.takeUnretainedValue(),
              let attrStr = obj as? NSAttributedString else { return nil }
        let text = attrStr.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: - Contact name resolution

    private func loadContactNames() async -> [String: String] {
        // CNContactStore requires Contacts permission — fail gracefully if denied.
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status == .authorized || status == .notDetermined else { return [:] }

        // The non-Sendable store lives entirely inside the detached task, and the
        // access request uses the completion-handler API — awaiting the async
        // variant would send the store across regions (Swift 6 strict concurrency).
        return await Task.detached(priority: .utility) {
            let store = CNContactStore()
            if status == .notDetermined {
                let granted: Bool = await withCheckedContinuation { continuation in
                    store.requestAccess(for: .contacts) { ok, _ in
                        continuation.resume(returning: ok)
                    }
                }
                guard granted else { return [:] }
            }
            var names: [String: String] = [:]
            let keysToFetch = [CNContactGivenNameKey, CNContactFamilyNameKey,
                               CNContactPhoneNumbersKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
            let request = CNContactFetchRequest(keysToFetch: keysToFetch)
            try? store.enumerateContacts(with: request) { contact, _ in
                let fullName = [contact.givenName, contact.familyName]
                    .filter { !$0.isEmpty }.joined(separator: " ")
                guard !fullName.isEmpty else { return }

                // Index by all phone numbers (normalised) and email addresses.
                // chat.db stores handles in E.164 format (e.g. +491712404386).
                // Contacts may store local format (e.g. 01712404386), so we store
                // the subscriber number (leading 0 stripped) for suffix matching.
                for phone in contact.phoneNumbers {
                    let digits = phone.value.stringValue
                        .components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
                    guard !digits.isEmpty else { continue }
                    names["+" + digits] = fullName
                    names[phone.value.stringValue] = fullName
                    if digits.count == 10 {
                        names["+1" + digits] = fullName
                    }
                    let subscriber = digits.hasPrefix("0") ? String(digits.dropFirst()) : digits
                    if subscriber.count >= 7 {
                        names[subscriber] = fullName
                    }
                }
                for email in contact.emailAddresses {
                    names[email.value as String] = fullName
                }
            }
            return names
        }.value
    }
}
