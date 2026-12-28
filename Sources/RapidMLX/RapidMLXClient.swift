//
//  RapidMLXClient.swift
//  rapid-mlx-swift
//
//  Created by Ben Herbert on 03/07/2026.
//

import Foundation

public actor RapidMLXClient {
    
    public let baseURL: URL
    public let apiKey: String?
    public let session: URLSession
    public let encoder: JSONEncoder
    public let decoder: JSONDecoder
    
    
    #if os(macOS)
    private var loaded_model: String? = ""
    var process: Process?
    #else
    #error("RapidMLX requires macOS 15 or later.")
    #endif
    
    public init(
        baseURL: URL = URL(string: "http://localhost:8000/v1")!,
        apiKey: String? = "not-needed",
        session: URLSession = .shared,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder()
    ){
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.session = session
        self.encoder = encoder
        self.decoder = decoder
    }
    
    //  MARK: - General Chat (No streaming)
    public func chat(
        _ messages: [ChatMessage],
        model: String = "default"
    ) async throws -> ChatCompletionResponse {
        
        let requestBody = ChatCompletionRequest(
            model: model,
            messages: messages
        )
        
        return try await chat(requestBody)
    }
    
    public func chat(_ body: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        let request = try chatRequest(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Self.transportError(for: error)
        }
        
        guard let httpResponse = response as? HTTPURLResponse else {
            throw RapidMLXError.invalidResponse
        }
        
        guard (200...299).contains(httpResponse.statusCode) else {
            let responseBody = String(data: data, encoding: .utf8)
            throw RapidMLXError.httpError(
                statusCode: httpResponse.statusCode,
                body: responseBody
            )
        }
        
        let decoded = try decoder.decode(
            ChatCompletionResponse.self,
            from: data
        )
        
        guard !decoded.choices.isEmpty else {
            throw RapidMLXError.emptyChoices
        }
        
        
        return decoded
    }
    
    // MARK: - Streaming chat
    
    public nonisolated func chatStream(
        _ messages: [ChatMessage],
        model: String = "default"
    ) -> AsyncThrowingStream<ChatCompletionChunk, Error> {
        let requestBody = ChatCompletionRequest(
            model: model,
            messages: messages,
            stream: true
        )
        return chatStream(requestBody)
    }
    
    public nonisolated func chatStream(
        _ body: ChatCompletionRequest
    ) -> AsyncThrowingStream<ChatCompletionChunk, Error> {
        Self.makeStream { continuation in
            let request = try self.streamingRequest(body)
            try await self.consumeStream(request) { chunk in
                continuation.yield(chunk)
                return .continue
            }
        }
    }

    /// Measures time to first visible text for one chat, then cancels the remaining response.
    public nonisolated func benchmarkTTFT(
        _ messages: [ChatMessage],
        model: String = "default"
    ) async throws -> TTFTBenchmark {
        try await benchmarkTTFT(ChatCompletionRequest(model: model, messages: messages))
    }

    /// Sends a separate streaming request and measures latency up to the first visible text.
    ///
    /// Uses the client's session, credentials and codecs. Role, reasoning-only and tool
    /// deltas can establish first-chunk latency. Only non-whitespace content in the first
    /// choice completes the benchmark. No tools are executed.
    ///
    /// - Throws: `RapidMLXError.streamingError` if the stream ends without visible text.
    ///   Encoding, transport, HTTP and decoding failures propagate as in `chatStream`.
    public nonisolated func benchmarkTTFT(_ body: ChatCompletionRequest) async throws -> TTFTBenchmark {
        let clock = ContinuousClock()
        let start = clock.now
        let request = try streamingRequest(body)
        let dispatch = clock.now
        var firstChunk: ContinuousClock.Instant?
        var result: TTFTBenchmark?

        try await consumeStream(request) { chunk in
            let received = clock.now
            if firstChunk == nil { firstChunk = received }
            guard let text = chunk.firstContentToken, text.contains(where: { !$0.isWhitespace }) else {
                return .continue
            }
            result = TTFTBenchmark(
                requestPreparation: start.duration(to: dispatch),
                firstChunkLatency: dispatch.duration(to: firstChunk ?? received),
                timeToFirstToken: start.duration(to: received),
                firstToken: text
            )
            return .stop
        }

        try Task.checkCancellation()
        guard let result else {
            throw RapidMLXError.streamingError("Stream ended without visible text for TTFT measurement")
        }
        return result
    }

    private nonisolated func chatRequest(_ body: ChatCompletionRequest) throws -> URLRequest {
        let url = Self.apiURL(baseURL: baseURL, path: "chat/completions")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try encoder.encode(body)
        return request
    }

    // Each public stream owns a single producer, including automatic tool rounds.
    static func makeStream<Element: Sendable>(
        _ produce: @escaping @Sendable (AsyncThrowingStream<Element, Error>.Continuation) async throws -> Void
    ) -> AsyncThrowingStream<Element, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await produce(continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private nonisolated func streamingRequest(_ body: ChatCompletionRequest) throws -> URLRequest {
        try Task.checkCancellation()
        let streamBody = ChatCompletionRequest(
            model: body.model,
            messages: body.messages,
            stream: true,
            tools: body.tools,
            toolChoice: body.toolChoice,
            parallelToolCalls: body.parallelToolCalls
        )
        var request = try chatRequest(streamBody)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        return request
    }

    private enum StreamAction { case `continue`, stop }

    private nonisolated func consumeStream(
        _ request: URLRequest,
        onChunk: (ChatCompletionChunk) -> StreamAction
    ) async throws {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw Self.transportError(for: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw RapidMLXError.invalidResponse
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }
            throw RapidMLXError.httpError(
                statusCode: httpResponse.statusCode,
                body: String(data: errorData, encoding: .utf8)
            )
        }

        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let event = try Self.parseSSELine(line, decoder: decoder) else { continue }
            switch event {
            case .chunk(let chunk):
                if onChunk(chunk) == .stop {
                    bytes.task.cancel()
                    return
                }
            case .done: return
            }
        }
    }

    // MARK: - SSE parsing
    
    enum SSEEvent {
        case chunk(ChatCompletionChunk)
        case done
    }
    
    static func parseSSELine(
        _ line: String,
        decoder: JSONDecoder
    ) throws -> SSEEvent? {
        let bytes = line.utf8
        guard bytes.starts(with: "data:".utf8) else { return nil }

        var payload = bytes.dropFirst(5)
        if payload.first == UInt8(ascii: " ") { payload = payload.dropFirst() }
        if payload.elementsEqual("[DONE]".utf8) { return .done }

        let chunk = try decoder.decode(ChatCompletionChunk.self, from: Data(payload))
        return .chunk(chunk)
    }
    
    // MARK: - List currently cached models
    
    public func listModels(showOnlyAliases: Bool = false) async throws -> ListModelResponse {
        let url = Self.apiURL(baseURL: baseURL, path: "models")
        var request = URLRequest(url: url)
        
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        
        if let apiKey, !apiKey.isEmpty {
            request
                .setValue(
                    "Bearer \(apiKey)",
                    forHTTPHeaderField: "Authorization"
                )
        }
        
        let (data, response) = try await session.data(for: request)
        
        guard let httpResponse = response as? HTTPURLResponse else {
            throw RapidMLXError.invalidResponse
        }
        
        guard (200...299).contains(httpResponse.statusCode) else{
            let responseBody = String(data: data, encoding: .utf8)
            throw RapidMLXError
                .httpError(
                    statusCode: httpResponse.statusCode,
                    body: responseBody
                )
        }
        
        let decoded = try decoder.decode(ListModelResponse.self, from: data)
        
        
        if showOnlyAliases {
            return ListModelResponse(
                object: decoded.object,
                models: decoded.models.filter { !$0.id.contains("/") }
            )
        }
        
        return decoded
    }
    
    // MARK: - Event-based streaming
    
    /// Streams chat completions as high-level events, automatically accumulating
    /// tool call deltas internally.
    ///
    /// This uses the same parser as ``chatStream(_:)`` with a ``ChunkAccumulator`` so consumers
    /// do not need to manually reassemble tool call deltas.
    ///
    /// ```swift
    /// for try await event in client.chatStreamEvents(request) {
    ///     switch event {
    ///     case .content(let token): print(token, terminator: "")
    ///     case .toolCallsReady(let calls): // Tools have been called, can then choose to show that in output.
    ///     case .finished(let msg): history.append(msg)
    ///     }
    /// }
    /// ```
    public nonisolated func chatStreamEvents(
        _ body: ChatCompletionRequest
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        Self.makeStream { continuation in
            let message = try await self.streamMessage(body, into: continuation)
            continuation.yield(.finished(message))
        }
    }

    /// Forward incremental events directly. The caller decides whether this round is final.
    nonisolated func streamMessage(
        _ body: ChatCompletionRequest,
        into continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    ) async throws -> ChatMessage {
        var accumulator = ChunkAccumulator()
        var emittedToolCallsReady = false
        let request = try streamingRequest(body)
        try await consumeStream(request) { chunk in
            accumulator.append(chunk)
            if let token = chunk.firstContentToken {
                continuation.yield(.content(token))
            }
            if chunk.isToolCallFinish, !emittedToolCallsReady,
               let calls = accumulator.message.toolCalls, !calls.isEmpty {
                continuation.yield(.toolCallsReady(calls))
                emittedToolCallsReady = true
            }
            return .continue
        }

        try Task.checkCancellation()
        let message = accumulator.message
        if !emittedToolCallsReady, let calls = message.toolCalls, !calls.isEmpty {
            continuation.yield(.toolCallsReady(calls))
        }
        return message
    }

    /// Convenience overload that builds a ``ChatCompletionRequest`` for you.
    public nonisolated func chatStreamEvents(
        _ messages: [ChatMessage],
        model: String = "default",
        tools: [ChatCompletionTool]? = nil,
        toolChoice: ToolChoice? = nil,
        parallelToolCalls: Bool? = nil
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        let request = ChatCompletionRequest(
            model: model,
            messages: messages,
            tools: tools,
            toolChoice: toolChoice,
            parallelToolCalls: parallelToolCalls
        )
        return chatStreamEvents(request)
    }
    
}

extension RapidMLXClient {
    /// Builds an API URL while accepting both server-root and `/v1` base URLs.
    /// This keeps existing callers that pass `http://localhost:8000` working while
    /// making the documented `/v1` default unambiguous.
    static func apiURL(baseURL: URL, path: String) -> URL {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let apiBase: URL
        if baseURL.pathComponents.last == "v1" {
            apiBase = baseURL
        } else {
            apiBase = baseURL.appendingPathComponent("v1", isDirectory: true)
        }
        return apiBase.appendingPathComponent(normalizedPath)
    }

    static func serverURL(baseURL: URL, path: String) -> URL {
        let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let serverBase = baseURL.pathComponents.last == "v1"
            ? baseURL.deletingLastPathComponent()
            : baseURL
        return serverBase.appendingPathComponent(normalizedPath)
    }

    private static func transportError(for error: Error) -> Error {
        guard let urlError = error as? URLError else {
            return error
        }

        switch urlError.code {
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
            return RapidMLXError.serverUnavailable
        case .timedOut:
            return RapidMLXError.timeout
        default:
            return RapidMLXError.transport(urlError)
        }
    }
}

#if os(macOS)
extension RapidMLXClient {

    @discardableResult
    func runCommand(arguments: [String]) throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let executable = home
            .appendingPathComponent(".local")
            .appendingPathComponent("bin")
            .appendingPathComponent("rapid-mlx")

        let task = Process()
        task.executableURL = executable
        task.arguments = arguments

        let out = Pipe()
        let err = Pipe()
        task.standardOutput = out
        task.standardError = err

        try task.run()
        task.waitUntilExit()

        let outputData = out.fileHandleForReading.readDataToEndOfFile()
        let errorData = err.fileHandleForReading.readDataToEndOfFile()

        if task.terminationStatus != 0 {
            let errorString = String(decoding: errorData, as: UTF8.self)
            throw NSError(
                domain: "rapid-mlx",
                code: Int(
                    task.terminationStatus
                ),
                userInfo: [NSLocalizedDescriptionKey: errorString]
            )
        }

        return String(decoding: outputData, as: UTF8.self)
    }
    
    
}

// MARK: - Model Management

extension RapidMLXClient {
    
    public func manual_serve(model: String) throws {
        guard process?.isRunning != true else {
            throw RapidMLXError.modelAlreadyServed
        }
        
        let home = FileManager.default.homeDirectoryForCurrentUser
        let executable = home
            .appendingPathComponent(".local")
            .appendingPathComponent("bin")
            .appendingPathComponent("rapid-mlx")
        
        let task = Process()
        task.executableURL = executable
        task.arguments = ["serve", model]
        
        let out = Pipe()
        let err = Pipe()
        task.standardOutput = out
        task.standardError = err
        
        try task.run()
        process = task
        self.loaded_model = model
    }
    
    public func stopServe() async throws {
        guard let process, process.isRunning else {
            throw RapidMLXError.noModelRunning
        }
        
        await withCheckedContinuation { (
            continuation: CheckedContinuation<Void,
            Never>
        ) in
            process.terminationHandler = { _ in
                continuation.resume()
            }
            process.terminate()
        }
        self.process = nil
        self.loaded_model = ""
    }
    
    public func serve(model: String, pollInterval: TimeInterval = 0.1, maxRetries: Int = 500) async throws {
        
        // If the requested model is already served, then do nothing.
        if self.process != nil && self.loaded_model == model { return }
        else if self.process != nil { try await stopServe() }
            
            
        //Wait for model to be stopped and `process` to be set to nil.
        try await waitForFreeProcess()
            
        try manual_serve(model: model)
        //Checks every 100ms for 50 seconds. 
        try await waitForModelReady(
            pollInterval: pollInterval,
            maxRetries: maxRetries
        )
    }
    
    public func waitForFreeProcess() async throws {
        for _ in 0..<10 {
            if process == nil {
                return
            }
            try await Task.sleep(for: .seconds(0.25))
        }
    }
}
// MARK: Pull Model
extension RapidMLXClient {
    
    /// Download a model.
    ///
    /// Use this method to pull a model using RapidMLX Terminal Commands.
    /// As the RapidMLX API does not expose a *pull* endpoint, we must use terminal commands.
    /// Therefore we can't **easily** get a live progress of the download.
    ///
    /// ```swift
    /// let client = RapidMLXClient()
    /// let alias = "bonsai-1.7b-2bit"
    /// let begun = try? await client.pull(alias: alias)
    /// ```
    /// - Parameters:
    ///     - alias: a valid RapidMLX defined alias.
    ///     - hfRepo: a valid huggingface repo name
    ///
    /// - Throws: ``RapidMLXError``
    ///     - RapidMLXError.invalidModel
    ///     - RapidMLXError.pullModelError
    public func pull(alias: String?, hfRepo: String?) async throws{
        // Whack it on a 'background' thread
        
        var args: [String] = ["pull"]
        
        if let alias {
            args.append(alias)
        }
        else if let hfRepo {
            args.append(hfRepo)
        }else{
            throw RapidMLXError.invalidModel
        }
        do {
            try runCommand(arguments: args)
        }catch{
            throw RapidMLXError.pullModelError(error.localizedDescription)
        }
    }
    
}

// MARK: Delete Model

extension RapidMLXClient {
    
    /// Placeholder `rapid-mlx ls` prints in the alias column for models that
    /// were pulled by HF repo and have no registered alias.
    private static let unmappedAlias = "(unmapped)"
    
    /// Delete a model
    /// ```swift
    /// let client = RapidMLXClient()
    /// let alias = "gemma-4-e2b-4bit"
    /// if client.delete(alias: alias) {
    ///     //Deleted model.
    /// }
    /// ```
    /// - Parameters:
    ///     - alias: a valid RapidMLX defined alias, or the "(unmapped)"
    ///       placeholder returned by ``getModels()`` for alias-less models.
    ///     - hfRepo: a valid huggingface repo name
    ///
    /// Use this method to delete a model from the local huggingface cache.
    /// The local RapidMLX local server doesn't expose an API for deleting a model, therefore must
    /// use RapidMLX terminal commands.
    ///
    /// When the alias is missing or is the "(unmapped)" placeholder, the model
    /// is deleted by its HF repo instead.
    public func delete(alias: String? = "(unmapped)", hfRepo: String? = "(unmapped)") throws -> Bool {
        let target: String
        if let alias, alias != Self.unmappedAlias {
            target = alias
        } else if let hfRepo {
            target = hfRepo
        } else {
            return false
        }
        
        print("Target model for deletion: " + target)
        
        try runCommand(arguments: ["rm", "-y", target])
        return true
    }
}

// MARK: - Get Downloaded Models

extension RapidMLXClient {
    
    public struct RapidModel: Sendable {
        public let alias: String
        public let hfRepo: String
        public let size: String
        public let modified: String
        
        public var id: String {
            "\(alias)|\(hfRepo)"
        }
    }
    
    public func getModels() throws -> [RapidModel] {
        let raw = try runCommand(arguments: ["ls"])
        let lines = raw.components(separatedBy: "\n")

        guard let headerIndex = lines.firstIndex(where: { $0.contains("Alias") && $0.contains("HF repo") }) else {
            return []
        }

        let dataLines = lines[(headerIndex + 1)...]
            .drop(
                while: { isSeparator($0) || $0.trimmingCharacters(
                    in: .whitespaces
                ).isEmpty
                })
            .prefix(
                while: { !isSeparator($0) && !$0.trimmingCharacters(
                    in: .whitespaces
                ).isEmpty
                })

        return dataLines.compactMap { line -> RapidModel? in
            let columns = line
                .split(separator: " ", omittingEmptySubsequences: true)
                .map(String.init)

            guard columns.count >= 6 else { return nil }

            let alias = columns[0]
            let hfRepo = columns[1]
            let size = "\(columns[columns.count - 4]) \(columns[columns.count - 3])"
            let modified = "\(columns[columns.count - 2]) \(columns[columns.count - 1])"

            return RapidModel(
                alias: alias,
                hfRepo: hfRepo,
                size: size,
                modified: modified
            )
        }
    }

    private func isSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed.allSatisfy { $0 == "─" }
    }
    
}

#endif

// MARK: - Easy calling to endpoint
extension RapidMLXClient {
    
    func fetch<T: Decodable>(_ endpoint: String, as type: T.Type = T.self) async throws -> T {
        let url = Self.serverURL(baseURL: baseURL, path: endpoint)
        
        let data: Data
        let response: URLResponse
        
        do {
            (data, response) = try await session.data(from: url)
            
            guard let httpResponse = response as? HTTPURLResponse else {
                throw RapidMLXError.invalidResponse
            }
            
            guard 200...299 ~= httpResponse.statusCode else {
                throw RapidMLXError
                    .httpError(statusCode: httpResponse.statusCode, body: "")
            }
        } catch let error as URLError {
            switch error.code {
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
                throw RapidMLXError.serverUnavailable
            case .timedOut:
                throw RapidMLXError.timeout
            default:
                throw RapidMLXError.transport(error)
            }
        }
        
        return try decoder.decode(T.self, from: data)
    }
}

// MARK: - Health Endpoint
extension RapidMLXClient {
    
    public struct HealthResponse: Decodable {
        public let status: String
        public let ready: Bool
        public let model_loaded: Bool
        public let model_name: String
        
        public init(
            status: String,
            ready: Bool,
            model_loaded: Bool,
            model_name: String
        ){
            self.status = status
            self.ready = ready
            self.model_loaded = model_loaded
            self.model_name = model_name
        }
    }
    
    public func getHealth() async throws -> HealthResponse {
        let health: HealthResponse = try await fetch("/healthz")
        return health
    }
}
//MARK: - Health/Ready endpoint
extension RapidMLXClient {
    
    public struct IsModelReady: Decodable {
        public let ready: Bool
        public let model: String
        
        public init(ready: Bool, model: String) {
            self.ready = ready
            self.model = model
        }
    }
    
    public func getSimpleStatus() async throws -> IsModelReady {
        let ready: IsModelReady = try await fetch("/health/ready")

        return ready
    }
    
    /// Polls the health endpoint until the model is fully loaded and ready to serve requests.
    public func waitForModelReady(pollInterval: TimeInterval = 1.0, maxRetries: Int = 30) async throws {
        for _ in 0..<maxRetries {
            do {
                let status = try await getSimpleStatus()
                if status.ready {
                    return
                }
            } catch {
                // Ignore errors and keep polling (e.g., connection refused while server starts)
            }
            try await Task
                .sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        throw RapidMLXError.timeout
    }
    
}
