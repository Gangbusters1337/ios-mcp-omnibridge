import Foundation
import Contacts
import EventKit
import SQLite3

final class PersonalDataModule: HardwareModule {
    let namespace = "data"
    let methods = [
        "contacts_search",
        "calendar_events",
        "calendar_create",
        "reminders_list",
        "reminders_create",
        "file_list",
        "file_read",
        "file_write",
        "file_delete",
        "sql_exec"
    ]

    private let eventStore = EKEventStore()
    private let fm = FileManager.default
    private let sqlQueue = DispatchQueue(label: "com.omnibridge.sqlite")

    private var filesRoot: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("OmniBridgeFiles", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func handle(method: String, params: [String: Any]) async throws -> Any {
        switch method {
        case "contacts_search":
            let query = (params["query"] as? String ?? "").lowercased()
            let limit = max(1, min(200, params["limit"] as? Int ?? 30))
            return try await searchContacts(query: query, limit: limit)

        case "calendar_events":
            let days = params["days"] as? Double ?? 7.0
            return try await fetchCalendarEvents(days: days)

        case "calendar_create":
            guard let title = params["title"] as? String, !title.isEmpty else {
                throw BridgeError.invalidParams("Missing title")
            }
            let startISO = params["start_iso"] as? String
            let durationMin = params["duration_minutes"] as? Double ?? 60.0
            let notes = params["notes"] as? String
            return try await createCalendarEvent(title: title, startISO: startISO, durationMinutes: durationMin, notes: notes)

        case "reminders_list":
            let includeCompleted = params["include_completed"] as? Bool ?? false
            return try await listReminders(includeCompleted: includeCompleted)

        case "reminders_create":
            guard let title = params["title"] as? String, !title.isEmpty else {
                throw BridgeError.invalidParams("Missing title")
            }
            let notes = params["notes"] as? String
            return try await createReminder(title: title, notes: notes)

        case "file_list":
            let subdir = params["path"] as? String ?? ""
            let dir = try safeFileURL(subdir)
            let items = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey])
            let list: [[String: Any]] = items.map { url in
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                return [
                    "name": url.lastPathComponent,
                    "isDirectory": vals?.isDirectory ?? false,
                    "size": vals?.fileSize ?? 0
                ]
            }
            return ["files": list]

        case "file_read":
            guard let rel = params["path"] as? String else {
                throw BridgeError.invalidParams("Missing path")
            }
            let url = try safeFileURL(rel)
            let data = try Data(contentsOf: url)
            let asBase64 = params["base64"] as? Bool ?? false
            if asBase64 {
                return ["path": rel, "base64": data.base64EncodedString(), "bytes": data.count]
            }
            return ["path": rel, "content": String(data: data, encoding: .utf8) ?? "", "bytes": data.count]

        case "file_write":
            guard let rel = params["path"] as? String else {
                throw BridgeError.invalidParams("Missing path")
            }
            let url = try safeFileURL(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data: Data
            if let b64 = params["base64"] as? String, let decoded = Data(base64Encoded: b64) {
                data = decoded
            } else if let text = params["content"] as? String, let d = text.data(using: .utf8) {
                data = d
            } else {
                throw BridgeError.invalidParams("Provide content or base64")
            }
            try data.write(to: url, options: .atomic)
            return ["written": rel, "bytes": data.count]

        case "file_delete":
            guard let rel = params["path"] as? String else {
                throw BridgeError.invalidParams("Missing path")
            }
            let url = try safeFileURL(rel)
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
                return ["deleted": rel]
            }
            return ["deleted": false, "path": rel]

        case "sql_exec":
            guard let sql = params["sql"] as? String, !sql.isEmpty else {
                throw BridgeError.invalidParams("Missing sql")
            }
            let dbName = params["db"] as? String ?? "omnibridge.sqlite"
            return try executeSQL(sql: sql, dbName: dbName)

        default:
            throw BridgeError.unknownMethod("data.\(method)")
        }
    }

    private func safeFileURL(_ rel: String) throws -> URL {
        let cleaned = rel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleaned.contains("..") {
            throw BridgeError.invalidParams("Path traversal not allowed")
        }
        return cleaned.isEmpty ? filesRoot : filesRoot.appendingPathComponent(cleaned)
    }

    // MARK: - Contacts
    private func searchContacts(query: String, limit: Int) async throws -> [String: Any] {
        let store = CNContactStore()
        let granted = try await store.requestAccess(for: .contacts)
        guard granted else {
            throw BridgeError.permissionDenied("Contacts permission denied")
        }
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor
        ]
        var results: [[String: Any]] = []
        let req = CNContactFetchRequest(keysToFetch: keys)
        try store.enumerateContacts(with: req) { contact, stop in
            let fullName = "\(contact.givenName) \(contact.familyName)".trimmingCharacters(in: .whitespaces)
            let phones = contact.phoneNumbers.map { $0.value.stringValue }
            let emails = contact.emailAddresses.map { String($0.value) }
            let hay = "\(fullName) \(phones.joined(separator: " ")) \(emails.joined(separator: " "))".lowercased()
            if query.isEmpty || hay.contains(query) {
                results.append([
                    "name": fullName,
                    "phones": phones,
                    "emails": emails
                ])
                if results.count >= limit {
                    stop.pointee = true
                }
            }
        }
        return ["contacts": results, "count": results.count]
    }

    // MARK: - Calendar & Reminders
    private func requestCalendarAccess() async throws {
        if #available(iOS 17.0, *) {
            let ok = try await eventStore.requestFullAccessToEvents()
            if !ok { throw BridgeError.permissionDenied("Calendar permission denied") }
        } else {
            let ok: Bool = try await withCheckedThrowingContinuation { cont in
                eventStore.requestAccess(to: .event) { granted, err in
                    if let err = err { cont.resume(throwing: err) }
                    else { cont.resume(returning: granted) }
                }
            }
            if !ok { throw BridgeError.permissionDenied("Calendar permission denied") }
        }
    }

    private func requestReminderAccess() async throws {
        if #available(iOS 17.0, *) {
            let ok = try await eventStore.requestFullAccessToReminders()
            if !ok { throw BridgeError.permissionDenied("Reminders permission denied") }
        } else {
            let ok: Bool = try await withCheckedThrowingContinuation { cont in
                eventStore.requestAccess(to: .reminder) { granted, err in
                    if let err = err { cont.resume(throwing: err) }
                    else { cont.resume(returning: granted) }
                }
            }
            if !ok { throw BridgeError.permissionDenied("Reminders permission denied") }
        }
    }

    private func fetchCalendarEvents(days: Double) async throws -> [String: Any] {
        try await requestCalendarAccess()
        let start = Date()
        let end = start.addingTimeInterval(max(1.0, days) * 86400.0)
        let pred = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        let fmt = ISO8601DateFormatter()
        let events: [[String: Any]] = eventStore.events(matching: pred).map { ev in
            [
                "id": ev.eventIdentifier ?? "",
                "title": ev.title ?? "",
                "start": fmt.string(from: ev.startDate),
                "end": fmt.string(from: ev.endDate),
                "location": ev.location ?? "",
                "notes": ev.notes ?? ""
            ]
        }
        return ["events": events, "count": events.count]
    }

    private func createCalendarEvent(title: String, startISO: String?, durationMinutes: Double, notes: String?) async throws -> [String: Any] {
        try await requestCalendarAccess()
        let fmt = ISO8601DateFormatter()
        let start = startISO.flatMap { fmt.date(from: $0) } ?? Date().addingTimeInterval(3600)
        let ev = EKEvent(eventStore: eventStore)
        ev.title = title
        ev.startDate = start
        ev.endDate = start.addingTimeInterval(max(5, durationMinutes) * 60.0)
        ev.notes = notes
        ev.calendar = eventStore.defaultCalendarForNewEvents
        try eventStore.save(ev, span: .thisEvent)
        return ["created": true, "id": ev.eventIdentifier ?? "", "title": title]
    }

    private func listReminders(includeCompleted: Bool) async throws -> [String: Any] {
        try await requestReminderAccess()
        let pred = eventStore.predicateForReminders(in: nil)
        let reminders: [EKReminder] = await withCheckedContinuation { cont in
            eventStore.fetchReminders(matching: pred) { list in
                cont.resume(returning: list ?? [])
            }
        }
        let filtered = reminders.filter { includeCompleted || !$0.isCompleted }
        let items: [[String: Any]] = filtered.map { r in
            [
                "id": r.calendarItemIdentifier,
                "title": r.title ?? "",
                "completed": r.isCompleted,
                "notes": r.notes ?? ""
            ]
        }
        return ["reminders": items, "count": items.count]
    }

    private func createReminder(title: String, notes: String?) async throws -> [String: Any] {
        try await requestReminderAccess()
        let rem = EKReminder(eventStore: eventStore)
        rem.title = title
        rem.notes = notes
        rem.calendar = eventStore.defaultCalendarForNewReminders()
        try eventStore.save(rem, commit: true)
        return ["created": true, "id": rem.calendarItemIdentifier, "title": title]
    }

    // MARK: - Native SQLite3
    private func executeSQL(sql: String, dbName: String) throws -> [String: Any] {
        let safeDB = dbName.replacingOccurrences(of: "..", with: "").replacingOccurrences(of: "/", with: "_")
        let dbURL = filesRoot.appendingPathComponent(safeDB)

        return try sqlQueue.sync {
            var db: OpaquePointer?
            guard sqlite3_open(dbURL.path, &db) == SQLITE_OK else {
                let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open SQLite DB"
                if let db = db { sqlite3_close(db) }
                throw BridgeError.executionFailed(msg)
            }
            defer { sqlite3_close(db) }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw BridgeError.executionFailed("SQL prepare error: \(msg)")
            }
            defer { sqlite3_finalize(stmt) }

            var rows: [[String: Any]] = []
            let colCount = sqlite3_column_count(stmt)

            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_ROW {
                    var row: [String: Any] = [:]
                    for i in 0..<colCount {
                        let colName = String(cString: sqlite3_column_name(stmt, i))
                        switch sqlite3_column_type(stmt, i) {
                        case SQLITE_INTEGER:
                            row[colName] = sqlite3_column_int64(stmt, i)
                        case SQLITE_FLOAT:
                            row[colName] = sqlite3_column_double(stmt, i)
                        case SQLITE_TEXT:
                            if let ptr = sqlite3_column_text(stmt, i) {
                                row[colName] = String(cString: ptr)
                            } else {
                                row[colName] = ""
                            }
                        case SQLITE_BLOB:
                            if let ptr = sqlite3_column_blob(stmt, i) {
                                let len = Int(sqlite3_column_bytes(stmt, i))
                                row[colName] = Data(bytes: ptr, count: len).base64EncodedString()
                            } else {
                                row[colName] = ""
                            }
                        default:
                            row[colName] = NSNull()
                        }
                    }
                    rows.append(row)
                } else if step == SQLITE_DONE {
                    break
                } else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    throw BridgeError.executionFailed("SQL step error: \(msg)")
                }
            }

            return [
                "rows": rows,
                "rowCount": rows.count,
                "changes": Int(sqlite3_changes(db)),
                "lastInsertRowId": sqlite3_last_insert_rowid(db)
            ]
        }
    }
}
