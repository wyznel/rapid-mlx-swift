import Foundation
import Testing
@testable import RapidMLX

// Each request selects its own fixture so tests can run concurrently.
private final class StreamReplay: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let json: Any
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                json = try JSONSerialization.jsonObject(with: stream)
            } else {
                json = try JSONSerialization.jsonObject(with: request.httpBody ?? Data())
            }
            let body = try #require(json as? [String: Any])
            let messages = try #require(body["messages"] as? [[String: Any]])
            let model = try #require(body["model"] as? String)
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer key")
            #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
            #expect(body["stream"] as? Bool == true)

            let response = HTTPURLResponse(
                url: try #require(request.url), statusCode: model == "error" ? 429 : 200,
                httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if model == "error" {
                send("slow down")
            } else if messages.last?["role"] as? String == "tool" {
                #expect(messages.last?["tool_call_id"] as? String == "call1")
                #expect(messages.last?["content"] as? String == "42")
                sendChunk(#"{"content":"café 🌍"}"#, finish: "stop")
            } else {
                send(": heartbeat\n\n")
                sendChunk(#"{"content":"first"}"#)
                sendChunk(#"{"tool_calls":[{"index":0,"id":"call1","function":{"name":"answer","arguments":"41"}}]}"#)
                if model != "fallback" {
                    sendChunk("{}", finish: "tool_calls")
                    sendChunk("{}", finish: "tool_calls")
                }
                send("data:[DONE]\n\ndata: malformed\n\n")
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func send(_ text: String) {
        client?.urlProtocol(self, didLoad: Data(text.utf8))
    }

    private func sendChunk(_ delta: String, finish: String? = nil) {
        let reason = finish.map { "\"\($0)\"" } ?? "null"
        send("""
        data:{"id":"1","object":"chunk","created":0,"model":"test",\
        "choices":[{"index":0,"delta":\(delta),"finish_reason":\(reason)}]}\n\n
        """)
    }
}

struct StreamReplayTests {
    private func makeClient() -> (RapidMLXClient, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamReplay.self]
        let session = URLSession(configuration: config)
        return (RapidMLXClient(apiKey: "key", session: session), session)
    }

    @Test("Tool rounds emit one ready event, then only the final message", arguments: ["normal", "fallback"])
    func toolRounds(model: String) async throws {
        let (client, session) = makeClient()
        defer { session.invalidateAndCancel() }
        let tool = Tool<Int, Int>(name: "answer", description: "", parameters: [:]) { $0 + 1 }
        let stream: AsyncThrowingStream<ChatStreamEvent, Error> = try client.chatWithTools(
            messages: [.user("test")], model: model, tools: [tool]
        )
        var events: [String] = []
        for try await event in stream {
            switch event {
            case .content(let token): events.append(token)
            case .toolCallsReady(let calls): events.append(contentsOf: calls.map(\.id))
            case .finished(let message): events.append("finished " + (message.content ?? ""))
            }
        }
        #expect(events == ["first", "call1", "café 🌍", "finished café 🌍"])
    }

    @Test("Tool cancellation propagates without producing a follow-up")
    func cancellation() async throws {
        let (client, session) = makeClient()
        defer { session.invalidateAndCancel() }
        let tool = Tool<Int, Int>(name: "answer", description: "", parameters: [:]) { _ in
            throw CancellationError()
        }
        let stream: AsyncThrowingStream<ChatStreamEvent, Error> = try client.chatWithTools(
            messages: [.user("test")], tools: [tool]
        )
        await #expect(throws: CancellationError.self) {
            for try await _ in stream {}
        }
    }

    @Test("HTTP failures include the response body and do not emit a finished message")
    func httpFailure() async throws {
        let (client, session) = makeClient()
        defer { session.invalidateAndCancel() }
        do {
            for try await _ in client.chatStreamEvents([.user("test")], model: "error") {
                Issue.record("Unexpected stream event")
            }
            Issue.record("Expected an HTTP error")
        } catch RapidMLXError.httpError(let code, let body) {
            #expect(code == 429)
            #expect(body == "slow down")
        }
    }
}
