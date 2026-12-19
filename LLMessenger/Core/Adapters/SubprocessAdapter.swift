import Foundation
import os

final class SubprocessAdapter: MessengerAdapter, @unchecked Sendable {
    let serviceID: String
    // .warning until start() has successfully completed. Matters because
    // PollEngine.pollOnce only calls adapter.start() when healthStatus != .ok;
    // if we default to .ok the subprocess never spawns and fetch() throws
    // .notRunning. The other three adapters (iMessage/Signal/Slack) also
    // default to .warning for the same reason.
    private let lifecycle = OSAllocatedUnfairLock(initialState: Lifecycle())
    var healthStatus: AdapterHealthResult.Status {
        lifecycle.withLock { $0.health }
    }

    private struct Lifecycle {
        var health: AdapterHealthResult.Status = .warning
        var generation = 0
        var stopsInProgress = 0
        var signingIn = false
    }

    private func setHealth(_ health: AdapterHealthResult.Status) {
        lifecycle.withLock { $0.health = health }
    }

    private let adapterPath: String
    private let adapterArgs: [String]
    private var config: [String: Any]
    private var savedTelegramCredentials: (apiId: String, apiHash: String)
    private var restoreTelegramCredentials = false
    private let requestTimeout: TimeInterval

    private var process: Process?
    private var writeHandle: FileHandle?
    private var readHandle: FileHandle?
    private var stderrHandle: FileHandle?

    private let ioQueue: DispatchQueue
    // Process and protocol state are confined to ioQueue.
    private var readBuffer = Data()
    private var echoesIDs = false
    private var abandonedIDs: Set<String> = []
    private var needsRestart = false
    private var needsAuth = false

    private let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(serviceID: String, adapterPath: String,
         adapterArgs: [String] = [], config: [String: Any],
         requestTimeout: TimeInterval = 30) {
        self.serviceID = serviceID
        self.adapterPath = adapterPath
        self.adapterArgs = adapterArgs
        self.config = config
        self.savedTelegramCredentials = (config["api_id"] as? String ?? "", config["api_hash"] as? String ?? "")
        self.requestTimeout = requestTimeout
        self.ioQueue = DispatchQueue(label: "com.llmessenger.adapter.\(serviceID)", qos: .default)
    }

    deinit {
        process?.terminate()
    }

    func start() async throws {
        try await performIO { isCancelled in
            try self.startProcess(isCancelled: isCancelled)
        }
    }

    func prepareTelegramSignIn(apiId: String, apiHash: String) async throws -> SubprocessAdapter {
        let reserved = lifecycle.withLock { state in
            guard !state.signingIn, state.stopsInProgress == 0 else { return false }
            state.signingIn = true
            return true
        }
        guard reserved else {
            throw AdapterError.initFailed("Telegram helper is already signing in or restarting.")
        }
        do {
            try await performIO { isCancelled in
                if isCancelled() { throw CancellationError() }
                let credentials = (apiId, apiHash)
                self.restoreTelegramCredentials = credentials != self.savedTelegramCredentials
                self.applyTelegramCredentials(credentials)
                do {
                    try self.startProcess(isCancelled: isCancelled)
                } catch {
                    self.restoreSavedTelegramCredentials()
                    throw error
                }
            }
        } catch {
            lifecycle.withLock { $0.signingIn = false }
            throw error
        }
        return self
    }

    func finishTelegramSignIn() {
        // Queue dismissal after any submitted auth request so its response can
        // still update the polling adapter's auth state.
        ioQueue.async {
            self.restoreSavedTelegramCredentials()
            self.lifecycle.withLock { $0.signingIn = false }
        }
    }

    func updateSavedTelegramCredentials(apiId: String, apiHash: String) {
        ioQueue.async {
            let credentials = (apiId, apiHash)
            guard credentials != self.savedTelegramCredentials else { return }
            self.savedTelegramCredentials = credentials
            self.restoreTelegramCredentials = false
            self.applyTelegramCredentials(credentials)
        }
    }

    private func restoreSavedTelegramCredentials() {
        guard restoreTelegramCredentials else { return }
        restoreTelegramCredentials = false
        applyTelegramCredentials(savedTelegramCredentials)
    }

    private func applyTelegramCredentials(_ credentials: (apiId: String, apiHash: String)) {
        guard config["api_id"] as? String != credentials.apiId ||
                config["api_hash"] as? String != credentials.apiHash else { return }
        stopProcess()
        config["api_id"] = credentials.apiId
        config["api_hash"] = credentials.apiHash
        // A poll may have observed healthy status before the queued change ran.
        // Its fetch can restart the helper even if it skipped start().
        needsRestart = true
    }

    private func startProcess(isCancelled: () -> Bool) throws {
        if isCancelled() { throw CancellationError() }
        guard process?.isRunning != true else { return }
        do {
            try launchProcess()
            try sendInit(isCancelled: isCancelled)
            setHealth(needsAuth ? .warning : .ok)
        } catch {
            // Drain stderr before stop() clears the handle, then terminate the process.
            let detail = drainStderr()
            stopProcess()
            setHealth(.error)
            if !detail.isEmpty {
                throw AdapterError.initFailed("\(error.localizedDescription)\n\(detail)")
            }
            throw error
        }
    }

    /// Non-blocking read of whatever stderr has accumulated since start.
    /// Strips lines containing credentials and returns only the first
    /// meaningful error line so tracebacks don't leak secrets into the UI.
    private func drainStderr() -> String {
        guard let handle = stderrHandle else { return "" }
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, 0) > 0 else { return "" }
        let data = handle.availableData
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return "" }
        return sanitizeStderr(text)
    }

    private func sanitizeStderr(_ raw: String) -> String {
        let lines = raw.components(separatedBy: .newlines)
        let safe = lines.filter { line in
            let lower = line.lowercased()
            return !lower.contains("api_id") &&
                   !lower.contains("api_hash") &&
                   !lower.contains("secret") &&
                   !lower.contains("token")
        }
        return safe.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
    }

    func stop() {
        _ = stop(preserveSignIn: false)
    }

    func stopUnlessSigningIn() -> Bool {
        stop(preserveSignIn: true)
    }

    private func stop(preserveSignIn: Bool) -> Bool {
        let shouldStop = lifecycle.withLock { state in
            guard !preserveSignIn || !state.signingIn else { return false }
            state.generation += 1
            state.stopsInProgress += 1
            return true
        }
        guard shouldStop else { return false }
        ioQueue.sync {
            stopProcess()
            lifecycle.withLock { $0.stopsInProgress -= 1 }
        }
        return true
    }

    private func stopProcess() {
        // EOF lets the helper finish cleanup and release its session files before
        // another helper starts. Retain the signal fallback for unresponsive helpers.
        try? writeHandle?.close()
        if let p = process {
            waitBrieflyForExit(p)
            if p.isRunning {
                p.terminate()
                waitBrieflyForExit(p)
            }
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                p.waitUntilExit()
            }
        }
        writeHandle = nil
        readHandle = nil
        stderrHandle = nil
        process = nil
        readBuffer.removeAll()
        echoesIDs = false
        abandonedIDs.removeAll()
        needsRestart = false
        needsAuth = false
        setHealth(.warning)
    }

    private func waitBrieflyForExit(_ process: Process) {
        let deadline = DispatchTime.now() + 2
        while process.isRunning && DispatchTime.now() < deadline {
            Thread.sleep(forTimeInterval: 0.025)
        }
    }

    private func launchProcess() throws {
        // Allow relaunch if the previous process has already exited.
        if let existing = process, existing.isRunning { return }
        process = nil; writeHandle = nil; readHandle = nil; stderrHandle = nil
        readBuffer.removeAll()
        echoesIDs = false
        abandonedIDs.removeAll()
        needsRestart = false
        needsAuth = false
        let p = Process()
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()

        p.executableURL = URL(fileURLWithPath: adapterPath)
        p.arguments = adapterArgs
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        p.terminationHandler = { [weak self] exited in
            guard let self else { return }
            self.ioQueue.async {
                if self.process === exited { self.setHealth(.error) }
            }
        }

        try p.run()
        process = p
        let input = inPipe.fileHandleForWriting
        writeHandle = input
        readHandle = outPipe.fileHandleForReading
        // Keep the stderr handle so drainStderr() can read it on start failure.
        stderrHandle = errPipe.fileHandleForReading
        guard fcntl(input.fileDescriptor, F_SETFL, O_NONBLOCK) != -1,
              fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw AdapterError.processClosed
        }
    }

    private func sendInit(isCancelled: () -> Bool) throws {
        let response = try exchange(["action": "init", "config": config],
                                    timeout: requestTimeout, isCancelled: isCancelled)
        guard response["success"] as? Bool == true else {
            let reason = response["error"] as? String ?? "unknown"
            throw AdapterError.initFailed(reason)
        }
        needsAuth = response["needs_auth"] as? Bool == true
    }

    func fetch(config: FetchConfig) async throws -> AdapterFetchResult {
        var req: [String: Any] = ["action": "fetch"]
        switch config.mode {
        case .byTime(let since):
            req["mode"] = "time"
            req["since"] = iso8601.string(from: since)
        case .byCount(let last):
            req["mode"] = "count"
            req["limit"] = last
        }

        let response = try await roundTrip(req, timeout: 300)
        let data = try JSONSerialization.data(withJSONObject: response)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try decoder.decode(FetchPayload.self, from: data)
        return AdapterFetchResult(conversations: payload.conversations)
    }

    func send(conversationID: String, text: String) async throws {
        let response = try await roundTrip([
            "action": "send",
            "conversation_id": conversationID,
            "text": text
        ])
        guard response["success"] as? Bool == true else {
            let reason = response["error"] as? String ?? "unknown"
            throw AdapterError.sendFailed(reason)
        }
    }

    func healthCheck() async -> AdapterHealthResult {
        do {
            let response = try await roundTrip(["action": "health"])
            let statusStr = response["status"] as? String ?? "error"
            let status = AdapterHealthResult.Status(rawValue: statusStr) ?? .error
            setHealth(status)
            return AdapterHealthResult(
                status: status,
                reason: response["reason"] as? String,
                retryAfter: response["retry_after"] as? Int
            )
        } catch {
            let status: AdapterHealthResult.Status
            if case RequestError.signInRequired = error {
                status = .warning
            } else {
                status = .error
            }
            setHealth(status)
            return AdapterHealthResult(status: status, reason: error.localizedDescription, retryAfter: nil)
        }
    }

    func listContacts() async -> [Contact] {
        // The remote adapter implements a `contacts` action that returns an array of
        // {id, display_name, is_group}. Falls back to empty if the adapter doesn't
        // support it (older versions, missing implementation, or daemon offline).
        guard let response = try? await roundTrip(["action": "contacts"], timeout: 10),
              response["success"] as? Bool == true,
              let raw = response["contacts"] as? [[String: Any]] else {
            return []
        }
        let svc = serviceID
        return raw.compactMap { entry -> Contact? in
            guard let convId = entry["id"] as? String, !convId.isEmpty,
                  let name = entry["display_name"] as? String, !name.isEmpty
            else { return nil }
            let isGroup = (entry["is_group"] as? Bool) ?? false
            return Contact(
                id: "\(svc):\(isGroup ? "group" : "dm"):\(convId)",
                displayName: name,
                handles: [ServiceHandle(service: svc, conversationId: convId, isGroup: isGroup)]
            )
        }
    }

    /// Typed, Sendable projection of an auth response — `[String: Any]` cannot
    /// cross the MainActor boundary under complete concurrency checking.
    struct AuthResponse: Sendable {
        let success: Bool
        let needs2FA: Bool
        let phoneCodeHash: String?
        let error: String?
    }

    func authRoundTrip(_ request: [String: String]) async throws -> AuthResponse {
        let resp = try await roundTrip(request)
        return AuthResponse(
            success: resp["success"] as? Bool == true,
            needs2FA: resp["needs_2fa"] as? Bool == true,
            phoneCodeHash: resp["phone_code_hash"] as? String,
            error: resp["error"] as? String
        )
    }

    private func roundTrip(_ request: [String: Any], timeout: TimeInterval? = nil) async throws -> [String: Any] {
        let request = IORequest(fields: request)
        return try await performIO { isCancelled in
            if isCancelled() { throw CancellationError() }
            let action = request.fields["action"] as? String
            let requiresSignIn = action == "fetch" || action == "send" || action == "health"
            if self.needsRestart && !(self.needsAuth && requiresSignIn) {
                self.stopProcess()
                do {
                    try self.startProcess(isCancelled: isCancelled)
                } catch {
                    self.needsRestart = true
                    throw error
                }
            }

            if self.needsAuth && requiresSignIn {
                throw RequestError.signInRequired(Theme.serviceName(self.serviceID))
            }
            let response = try self.exchange(request.fields, timeout: timeout ?? self.requestTimeout,
                                             isCancelled: isCancelled)
            if action == "auth_sign_in" || action == "auth_check_password",
               response["success"] as? Bool == true {
                self.needsAuth = false
                self.restoreTelegramCredentials = false
                self.setHealth(.ok)
            }
            return response
        }
    }

    private struct IORequest: @unchecked Sendable {
        // A JSON request assembled by the adapter and read only by ioQueue.
        let fields: [String: Any]
    }

    private func performIO<T>(_ operation: @escaping @Sendable (() -> Bool) throws -> T) async throws -> T {
        let generation = lifecycle.withLock { $0.generation }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ioQueue.async {
                    continuation.resume(with: Result {
                        try operation {
                            cancelled.withLock { $0 } || self.lifecycle.withLock {
                                $0.generation != generation || $0.stopsInProgress > 0
                            }
                        }
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func exchange(_ request: [String: Any], timeout: TimeInterval,
                          isCancelled: () -> Bool) throws -> [String: Any] {
        if isCancelled() { throw CancellationError() }
        guard process?.isRunning == true, let writeHandle, let readHandle else {
            throw AdapterError.notRunning
        }

        let id = UUID().uuidString
        let action = request["action"] as? String
        var request = request
        request["id"] = id
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(UInt8(ascii: "\n"))

        let deadline = DispatchTime.now() + timeout
        try writeRequest(data, to: writeHandle.fileDescriptor, action: action,
                         deadline: deadline, isCancelled: isCancelled)

        while true {
            if isCancelled() {
                try abandon(id: id, action: action, cause: CancellationError())
            }
            if DispatchTime.now() >= deadline {
                try abandon(id: id, action: action, cause: AdapterError.timeout)
            }

            if let newline = readBuffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = readBuffer[..<newline]
                readBuffer.removeSubrange(...newline)
                guard let response = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw AdapterError.invalidResponse
                }
                if let suppliedID = response["id"] {
                    guard let responseID = suppliedID as? String else { continue }
                    if responseID != id {
                        abandonedIDs.remove(responseID)
                        continue
                    }
                    echoesIDs = true
                } else {
                    // A legacy reply is unambiguous only if no prior reply is outstanding.
                    if !abandonedIDs.isEmpty {
                        needsRestart = true
                        if action == "send" { throw RequestError.deliveryUnknown }
                        throw AdapterError.invalidResponse
                    }
                    if action != "init" { echoesIDs = false }
                }
                return response
            }

            guard try waitForIO(readHandle.fileDescriptor, events: Int16(POLLIN), until: deadline) else {
                continue
            }
            let chunk = readHandle.availableData
            guard !chunk.isEmpty else { throw AdapterError.processClosed }
            readBuffer.append(chunk)
        }
    }

    private func writeRequest(_ data: Data, to fd: Int32, action: String?,
                              deadline: DispatchTime, isCancelled: () -> Bool) throws {
        var offset = 0
        do {
            try data.withUnsafeBytes { bytes in
                guard let address = bytes.baseAddress else { return }
                while offset < bytes.count {
                    if isCancelled() { throw CancellationError() }
                    if DispatchTime.now() >= deadline { throw AdapterError.timeout }

                    let written = Darwin.write(fd, address + offset, bytes.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written == -1 && errno == EAGAIN {
                        _ = try waitForIO(fd, events: Int16(POLLOUT), until: deadline)
                    } else if written != -1 || errno != EINTR {
                        throw AdapterError.processClosed
                    }
                }
            }
        } catch {
            // A partial line must never be followed by a new request on this pipe.
            if offset > 0 {
                needsRestart = true
                if action == "send" { throw RequestError.deliveryUnknown }
            }
            throw error
        }
    }

    private func waitForIO(_ fd: Int32, events: Int16, until deadline: DispatchTime) throws -> Bool {
        let now = DispatchTime.now()
        guard now < deadline else { return false }
        // Poll briefly so cancellation and stop() can interrupt reads and writes.
        let remaining = deadline.uptimeNanoseconds - now.uptimeNanoseconds
        let milliseconds = Int32(min(25, remaining / 1_000_000 + 1))
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        let ready = poll(&descriptor, 1, milliseconds)
        if ready == 0 || (ready < 0 && errno == EINTR) { return false }
        guard ready > 0, descriptor.revents & (events | Int16(POLLHUP)) != 0 else {
            throw AdapterError.processClosed
        }
        return true
    }

    private func abandon(id: String, action: String?, cause: Error) throws -> Never {
        if echoesIDs {
            abandonedIDs.insert(id)
        } else {
            needsRestart = true
        }
        if action == "send" { throw RequestError.deliveryUnknown }
        throw cause
    }

    private enum RequestError: LocalizedError {
        case deliveryUnknown
        case signInRequired(String)

        var errorDescription: String? {
            switch self {
            case .deliveryUnknown:
                return "Couldn't confirm delivery. Check the conversation before sending again."
            case .signInRequired(let service):
                return "\(service) needs sign-in. Open Settings → Services → \(service)."
            }
        }
    }
}

private struct FetchPayload: Decodable {
    let conversations: [AdapterConversation]
}
