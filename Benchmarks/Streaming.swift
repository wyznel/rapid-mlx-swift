// Run from the package root on macOS:
// swiftc -swift-version 6 -O -whole-module-optimization -parse-as-library Sources/RapidMLX/*.swift Sources/RapidMLX/Extensions/*.swift Benchmarks/Streaming.swift -o /tmp/rapid-mlx-bench
// /tmp/rapid-mlx-bench
import Foundation

private struct Payload: Codable {
    let text: String
}

private let tools: [any ToolProtocol] = (0..<8).map { index in
    Tool<Payload, Payload>(
        name: "echo_\(index)", description: "Return a string",
        parameters: ["text": ["type": "string", "description": "Text to echo"]],
        required: ["text"]
    ) { $0 }
}

private func chunk(_ delta: ChatCompletionChunkDelta, finish: String? = nil) -> ChatCompletionChunk {
    ChatCompletionChunk(
        id: "chatcmpl-123", object: "chat.completion.chunk", created: 1234567890,
        model: "default", choices: [.init(index: 0, delta: delta, finishReason: finish)]
    )
}

private func argument(_ text: String, start: Bool = false) -> ChatCompletionChunk {
    chunk(.init(toolCalls: [.init(
        index: 0, id: start ? "call_1" : nil,
        function: .init(name: start ? "echo_0" : nil, arguments: text)
    )]))
}

// Replay identical SSE bytes through URLSession without network or inference latency.
private final class Replay: URLProtocol {
    static func data(_ chunk: ChatCompletionChunk, count: Int = 1) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try! encoder.encode(chunk), as: UTF8.self)
        return Data(String(repeating: "data: \(json)\n\n", count: count).utf8)
    }

    static let done = Data("data: [DONE]\n\n".utf8)
    static let answer = data(chunk(.init(content: "word")), count: 1024)
        + data(chunk(.init(), finish: "stop")) + done
    static func call(_ count: Int) -> Data {
        data(argument("{\"text\":\"", start: true))
            + data(argument("word"), count: count)
            + data(argument("\"}")) + data(chunk(.init(), finish: "tool_calls")) + done
    }
    static let shortCall = call(256)
    static let longCall = call(4096)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        var bytes = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                precondition(count >= 0)
                if count == 0 { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }
        let body = try! JSONDecoder().decode(ChatCompletionRequest.self, from: bytes)
        precondition(body.stream == true)
        let result: Data
        if body.messages.last?.role == .tool {
            let resultLength = body.model == "long" ? 4096 : 256
            precondition(body.messages.last?.toolCallId == "call_1")
            precondition(body.messages.last?.content?.utf8.count == resultLength * 4 + 11)
            result = Self.answer
        } else if body.tools == nil {
            result = Self.answer
        } else {
            result = body.model == "long" ? Self.longCall : Self.shortCall
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
private enum Benchmarks {
    static func measure(_ label: String, iterations: Int = 1, _ work: () async throws -> Int) async rethrows {
        let expected = try await work()
        var samples = [Double]()
        for _ in 0..<9 {
            let start = DispatchTime.now().uptimeNanoseconds
            var total = 0
            for _ in 0..<iterations { total += try await work() }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            precondition(total == expected * iterations)
            samples.append(Double(elapsed) / Double(iterations) / 1_000_000)
        }
        print(label, String(format: "%.6f ms", samples.sorted()[4]))
    }

    static func replay(_ client: RapidMLXClient, model: String) async throws -> Int {
        let messages: [ChatMessage] = [.user("Echo this string")]
        let stream: AsyncThrowingStream<ChatStreamEvent, Error> = model == "text"
            ? client.chatStreamEvents(messages)
            : try client.chatWithTools(messages: messages, model: model, tools: tools)
        var tokens = 0, calls = 0, finished = 0
        for try await event in stream {
            switch event {
            case .content: tokens += 1
            case .toolCallsReady(let ready): calls += ready.count
            case .finished(let message): finished += message.content?.utf8.count ?? 0
            }
        }
        precondition(tokens == 1024 && finished == 4096 && calls == (model == "text" ? 0 : 1))
        return finished
    }

    static func main() async throws {
        try await run()
    }

    static func run() async throws {
        try await measure("Convert 8 tools", iterations: 100) {
            try tools.toChatCompletionTools().reduce(0) { $0 + $1.function.name.utf8.count }
        }
        let text = chunk(.init(content: "word"))
        let part = argument("word")
        let first = argument("{\"text\":\"", start: true)
        for count in [16, 256, 1024, 4096] {
            await measure("Accumulate \(count) argument fragments", iterations: count == 4096 ? 1 : 10) {
                var accumulator = ChunkAccumulator()
                accumulator.append(first)
                for _ in 0..<count { accumulator.append(part) }
                accumulator.append(argument("\"}"))
                return accumulator.message.toolCalls!.first!.function.arguments.utf8.count
            }
        }
        await measure("Accumulate 4096 text fragments", iterations: 25) {
            var accumulator = ChunkAccumulator()
            for _ in 0..<4096 { accumulator.append(text) }
            return accumulator.message.content!.utf8.count
        }
        let line = "data: " + String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
        let decoder = JSONDecoder()
        try await measure("Parse 1024 SSE lines") {
            var bytes = 0
            for _ in 0..<1024 {
                guard case .chunk(let value) = try RapidMLXClient.parseSSELine(line, decoder: decoder)
                else { preconditionFailure() }
                bytes += value.firstContentToken!.utf8.count
            }
            return bytes
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Replay.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = RapidMLXClient(session: session)
        for model in ["text", "short", "long"] {
            try await measure("Replay \(model)") { try await replay(client, model: model) }
        }
        try await measure("Replay text + short") {
            let textBytes = try await replay(client, model: "text")
            return try await textBytes + replay(client, model: "short")
        }
    }
}
