import Foundation
import Testing
@testable import RapidMLX

struct ToolConversionTests {
    private struct Input: Codable {}
    private struct CustomTool: ToolProtocol {
        let schema: any Codable & Sendable
    }

    @Test("Native and custom tool conversions match the Codable wire format")
    func equivalentSchemas() throws {
        let tools: [any ToolProtocol] = [
            Tool<Input, Input>(
                name: "search", description: "Find a café",
                parameters: [
                    "filters": ["type": "array", "items": ["enum": ["a", "b", nil]]],
                    "limit": ["type": "integer", "minimum": 1, "default": 2],
                    "flag": ["type": "boolean", "default": false]
                ], required: ["filters"]
            ) { $0 },
            Tool<Input, Input>(schema: ["name": "empty", "description": nil, "parameters": nil]) { $0 },
            Tool<Input, Input>(schema: ["name": "minimal"]) { $0 },
            CustomTool(schema: ChatCompletionTool(function: .init(name: "custom")))
        ]
        let reference = try tools.map {
            try JSONDecoder().decode(ChatCompletionTool.self, from: JSONEncoder().encode($0.schema))
        }
        #expect(try tools.toChatCompletionTools() == reference)
    }

    @Test("Unsupported tool schemas preserve encoding and decoding errors")
    func invalidSchemas() {
        let badNumber = Tool<Input, Input>(name: "bad", description: "",
                                           parameters: ["value": .number(.infinity)]) { $0 }
        #expect(throws: EncodingError.self) { try [badNumber].toChatCompletionTools() }
        let invalid = Tool<Input, Input>(schema: ["name": "bad", "description": 7]) { $0 }
        #expect(throws: DecodingError.self) { try [invalid].toChatCompletionTools() }
    }

    @Test("Long interleaved calls preserve Unicode, sparse indices and earlier snapshots")
    func fragmentedArguments() throws {
        var accumulator = ChunkAccumulator()
        func append(_ calls: [ToolCallChunkDelta]) {
            accumulator.append(.init(
                id: "1", object: "chunk", created: 0, model: "test",
                choices: [.init(index: 0, delta: .init(toolCalls: calls))]
            ))
        }
        append([
            .init(index: 7, id: "b", function: .init(name: "get_", arguments: "{")),
            .init(index: 2, id: "a", function: .init(name: "echo", arguments: "\""))
        ])
        let snapshot = accumulator.message
        for _ in 0..<4096 {
            append([.init(index: 2, function: .init(arguments: "🌍"))])
        }
        append([
            .init(index: 2, function: .init(arguments: "\"")),
            .init(index: 7, function: .init(name: "time", arguments: "}"))
        ])

        let calls = try #require(accumulator.message.toolCalls)
        #expect(calls.map(\.id) == ["a", "b"])
        #expect(try calls.first?.decodedArguments(String.self) == String(repeating: "🌍", count: 4096))
        #expect(calls.last?.function == FunctionCall(name: "get_time", arguments: "{}"))
        #expect(snapshot.toolCalls?.first?.function.arguments == "\"")
    }
}
