//
//  ChunkAccumulator.swift
//  rapid-mlx-swift
//
//  Created by Ben Herbert on 03/07/2026.
//

/// Accumulates the first choice of a streaming response into a final message.
struct ChunkAccumulator: Sendable {
    var role: ChatMessage.Role = .assistant
    private var content = ""
    private var toolCallBuilders: [Int: ToolCallBuilder] = [:]

    mutating func append(_ chunk: ChatCompletionChunk) {
        if let delta = chunk.choices.first?.delta {
            if let role = delta.role { self.role = role }
            if let text = delta.content { content.append(text) }
        }
        if let calls = chunk.firstToolCallDeltas { append(calls) }
    }

    private mutating func append(_ calls: [ToolCallChunkDelta]) {
        for call in calls {
            // Mutate in place so each fragment can reuse the growing string buffers.
            toolCallBuilders[call.index, default: ToolCallBuilder()].append(call)
        }
    }

    var message: ChatMessage {
        let tools = toolCallBuilders.isEmpty ? nil : toolCallBuilders
            .sorted { $0.key < $1.key }
            .compactMap { $0.value.toolCall }

        return ChatMessage(
            role: role,
            content: content.isEmpty ? nil : content,
            toolCalls: tools
        )
    }

    private struct ToolCallBuilder: Sendable {
        var id: String?
        var name = ""
        var arguments = ""

        mutating func append(_ delta: ToolCallChunkDelta) {
            if let id = delta.id { self.id = id }
            if let name = delta.function?.name { self.name.append(name) }
            if let arguments = delta.function?.arguments { self.arguments.append(arguments) }
        }

        var toolCall: ToolCall? {
            guard let id, !name.isEmpty else { return nil }
            return ToolCall(id: id, function: FunctionCall(name: name, arguments: arguments))
        }
    }
}
