//
//  ChatWithTools.swift
//  rapid-mlx-swift
//
//  Created by Ben Herbert on 06/07/2026.
//

import Foundation

extension RapidMLXClient {

    // MARK: - Streaming tool execution loop

    /// Streams a chat completion with automatic tool execution.
    ///
    /// This method handles the full tool-calling lifecycle:
    /// 1. Sends the initial request and streams content tokens
    /// 2. When the model requests tool calls, executes them via the tool's implementation
    /// 3. Sends tool results back and streams the follow-up response
    /// 4. Repeats if the model requests more tool calls (up to `maxRounds`)
    ///
    /// Content tokens from every round are yielded as ``ChatStreamEvent/content(_:)`` events.
    /// The final ``ChatStreamEvent/finished(_:)`` event contains the last assistant message.
    ///
    /// - Parameters:
    ///   - body: The initial chat completion request (should include tools).
    ///   - tools: The tools to execute.
    ///   - maxRounds: Maximum number of tool-calling round-trips. Default is 10.
    /// - Returns: A stream of ``ChatStreamEvent`` values.
    private nonisolated func chatWithTools(
        _ body: ChatCompletionRequest,
        tools: [any ToolProtocol],
        maxRounds: Int = 10
    ) -> AsyncThrowingStream<ChatStreamEvent, Swift.Error> {
        Self.makeStream { continuation in
            var messages = body.messages
            let executableTools = Self.indexTools(tools)
            for _ in 0..<maxRounds {
                let request = ChatCompletionRequest(
                    model: body.model,
                    messages: messages,
                    tools: body.tools,
                    toolChoice: body.toolChoice,
                    parallelToolCalls: body.parallelToolCalls
                )
                let message = try await self.streamMessage(request, into: continuation)
                guard let calls = message.toolCalls, !calls.isEmpty else {
                    continuation.yield(.finished(message))
                    return
                }

                messages.append(message)
                for call in calls {
                    messages.append(try await Self.execute(call, using: executableTools))
                }
            }
        }
    }

    /// Convenience overload that builds a ``ChatCompletionRequest`` for you and automatically executes tools.
    public nonisolated func chatWithTools(
        messages: [ChatMessage],
        model: String = "default",
        tools: [any ToolProtocol],
        toolChoice: ToolChoice? = .auto,
        parallelToolCalls: Bool? = nil,
        maxRounds: Int = 10
    ) throws -> AsyncThrowingStream<ChatStreamEvent, Swift.Error> {
        guard maxRounds > 0 else {
            throw RapidMLXError.invalidMaximumRounds(maxRounds)
        }
        let requestTools = try tools.toChatCompletionTools()
        
        let request = ChatCompletionRequest(
            model: model,
            messages: messages,
            tools: requestTools,
            toolChoice: toolChoice,
            parallelToolCalls: parallelToolCalls
        )
        return chatWithTools(request, tools: tools, maxRounds: maxRounds)
    }

    // MARK: - Non-streaming tool execution loop

    /// Executes a chat completion with automatic tool calling, returning the final response.
    ///
    /// Uses the non-streaming ``chat(_:)`` method internally. Loops up to `maxRounds`
    /// times if the model keeps requesting tool calls.
    ///
    /// - Parameters:
    ///   - body: The initial chat completion request (should include tools).
    ///   - tools: The tools to execute.
    ///   - maxRounds: Maximum number of tool-calling round-trips. Default is 10.
    /// - Returns: The final ``ChatCompletionResponse`` after all tool calls are resolved.
    private func chatWithTools(
        _ body: ChatCompletionRequest,
        tools: [any ToolProtocol],
        maxRounds: Int = 10
    ) async throws -> ChatCompletionResponse {
        var messages = body.messages
        let executableTools = Self.indexTools(tools)

        for _ in 0..<maxRounds {
            let request = ChatCompletionRequest(
                model: body.model,
                messages: messages,
                tools: body.tools,
                toolChoice: body.toolChoice,
                parallelToolCalls: body.parallelToolCalls
            )

            let response = try await chat(request)

            guard let toolCalls = response.firstToolCalls, !toolCalls.isEmpty else {
                return response
            }

            // Append the assistant message (with tool calls) to history.
            if let assistantMessage = response.firstMessage {
                messages.append(assistantMessage)
            }

            for call in toolCalls {
                messages.append(try await Self.execute(call, using: executableTools))
            }
        }

        // maxRounds exhausted -- make one final call without tools to get a text response.
        let finalRequest = ChatCompletionRequest(
            model: body.model,
            messages: messages
        )
        return try await chat(finalRequest)
    }

    /// Convenience overload that builds a ``ChatCompletionRequest`` for you and automatically executes tools.
    public func chatWithTools(
        messages: [ChatMessage],
        model: String = "default",
        tools: [any ToolProtocol],
        toolChoice: ToolChoice? = .auto,
        parallelToolCalls: Bool? = nil,
        maxRounds: Int = 10
    ) async throws -> ChatCompletionResponse {
        guard maxRounds > 0 else {
            throw RapidMLXError.invalidMaximumRounds(maxRounds)
        }
        let requestTools = try tools.toChatCompletionTools()
        
        let request = ChatCompletionRequest(
            model: model,
            messages: messages,
            tools: requestTools,
            toolChoice: toolChoice,
            parallelToolCalls: parallelToolCalls
        )
        
        return try await chatWithTools(request, tools: tools, maxRounds: maxRounds)
    }

    private static func indexTools(_ tools: [any ToolProtocol]) -> [String: any ExecutableTool] {
        var index: [String: any ExecutableTool] = [:]
        index.reserveCapacity(tools.count)
        for case let tool as any ExecutableTool in tools {
            if let name = tool.name, index[name] == nil {
                index[name] = tool
            }
        }
        return index
    }

    private static func execute(
        _ call: ToolCall, using tools: [String: any ExecutableTool]
    ) async throws -> ChatMessage {
        try Task.checkCancellation()
        do {
            guard let tool = tools[call.function.name] else {
                throw RapidMLXError.toolCallError("Unknown tool called by model: \(call.function.name)")
            }
            let result = try await tool.execute(arguments: call.function.arguments)
            return .toolResult(callId: call.id, content: result)
        } catch {
            if error is CancellationError { throw error }
            return .toolResult(callId: call.id, content: toolErrorResult(error))
        }
    }

    private nonisolated static func toolErrorResult(_ error: Error) -> String {
        let payload = ["error": String(describing: error)]
        guard let data = try? JSONEncoder().encode(payload),
              let string = String(data: data, encoding: .utf8) else {
            return #"{"error":"Tool execution failed"}"#
        }
        return string
    }
}
