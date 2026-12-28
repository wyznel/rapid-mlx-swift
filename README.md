> [!NOTE]
> This project is not directly affiliated with [RapidMLX](https://github.com/raullenchai/Rapid-MLX), it is developed and maintained independently.
# RapidMLX Swift

A lightweight Swift client for interacting with the [RapidMLX](https://github.com/raullenchai/Rapid-MLX) api.

## Requirements

- Swift 6.3+
- macOS 15+ / iOS 16+

## Installation

Add the package to your `Package.swift` dependencies:

```swift
dependencies: [
    .package(url: "https://github.com/wyznel/rapid-mlx-swift.git", from: "0.4.0")
]
```

## Usage

### Quick start

Start Rapid-MLX on your Mac first. On a physical iOS device, set `baseURL`
to the reachable address of the server on your Mac.

```swift
import RapidMLX

let client = RapidMLXClient()

let response = try await client.chat([
    .system("You are a helpful assistant."),
    .user("What is MLX?")
])

print(response.firstText ?? "No response")
```

### Custom server URL

```swift
let client = RapidMLXClient(
    baseURL: URL(string: "http://127.0.0.1:8000/v1")!,
    apiKey: "my-api-key"
)
```

### Server management on macOS

Local process and model management methods require the Rapid-MLX executable
at `~/.local/bin/rapid-mlx`. The HTTP client, including health checks and
TTFT measurements, works on both macOS and iOS.

```swift
// Start a local server process
try await client.serve(model: "mlx-community/Qwen2.5-Coder-7B-Instruct-4bit")

// Check if model is ready
let status = try await client.getSimpleStatus()
print(status.ready, status.model)

// Stop the server process
try await client.stopServe()
```

### Using a specific model

```swift
let response = try await client.chat(
    [.user("Hello")],
    model: "mlx-community/Llama-3-8B-Instruct-4bit"
)
```

### Building a request manually

```swift
let request = ChatCompletionRequest(
    model: "default",
    messages: [
        .user("Reply with the word: ok")
    ]
)

let response = try await client.chat(request)
```

### Streaming chat

```swift
for try await chunk in client.chatStream([.user("Tell me a story")]) {
    if let token = chunk.firstContentToken {
        print(token, terminator: "")
    }
}
print() // newline after stream ends
```

### Measuring time to first token

Use `benchmarkTTFT` from an async context with a running Rapid-MLX server.
Each call sends one separate streaming request, returns as soon as the first
choice contains non-whitespace text, and cancels the remaining response.
Use `chatStream` when you need the full reply.

```swift
import Foundation
import RapidMLX

let client = RapidMLXClient()
let sample = try await client.benchmarkTTFT([.user("Say hello")], model: "default")

print("TTFT", sample.timeToFirstToken.formatted(.units(allowed: [.milliseconds])))
print("Request preparation", sample.requestPreparation)
print("First chunk latency", sample.firstChunkLatency)
print("First fragment", sample.firstToken)
```

| Property | What it measures |
|----------|------------------|
| `requestPreparation` | Time spent building and encoding the HTTP request |
| `firstChunkLatency` | Time from dispatch to the first decoded chat chunk, including transport, server work and decoding |
| `timeToFirstToken` | Total elapsed time from the start of preparation to the first visible text, including both intervals above |
| `firstToken` | The original text fragment, including leading spaces. It can contain multiple model tokens |

The three timings are Swift `Duration` values measured with a monotonic clock.
Role-only, reasoning-only and tool-call chunks count toward first chunk latency.
Only `choices[0].delta.content` with non-whitespace text completes the measurement.
If the stream ends without it, the method throws `RapidMLXError.streamingError`.

You can also pass a `ChatCompletionRequest` to `try await client.benchmarkTTFT(request)`.
The client forces streaming and preserves the model, messages and tool settings.
It never executes tools. To compare models, use the same prompt and record the
first run separately because subsequent requests may reuse cached work.

### Tool calling

> See [TOOL_CALLING_TUTORIAL.md](TOOL_CALLING_TUTORIAL.md) for the full guide.

`chatWithTools` handles the entire tool-calling lifecycle. Define your tools with their execution closures, and the library manages the request/response loop automatically:

```swift
struct WeatherArgs: Codable {
    let location: String
}
struct WeatherResult: Codable {
    let temperature: Int
    let condition: String
}

let weatherTool = Tool<WeatherArgs, WeatherResult>(
    name: "get_weather",
    description: "Get the current weather for a location",
    parameters: [
        "type": "object",
        "properties": [
            "location": [
                "type": "string",
                "description": "The city name"
            ]
        ],
        "required": ["location"]
    ]
) { input in
    // Implement tool logic here
    return WeatherResult(temperature: 18, condition: "partly cloudy")
}

// Streaming with automatic tool execution
for try await event in try client.chatWithTools(messages: [.user("What is the weather in London?")], tools: [weatherTool]) {
    switch event {
    case .content(let token): print(token, terminator: "")
    case .toolCallsReady: break
    case .finished: break
    }
}

// Or non-streaming:
let response = try await client.chatWithTools(messages: [.user("What is the weather in London?")], tools: [weatherTool])
print(response.firstText ?? "")
```

## API Reference

### `RapidMLXClient`

| Property | Type | Default |
|----------|------|---------|
| `baseURL` | `URL` | `http://localhost:8000/v1` |
| `apiKey` | `String?` | `"not-needed"` |
| `session` | `URLSession` | `.shared` |
| `encoder` | `JSONEncoder` | `JSONEncoder()` |
| `decoder` | `JSONDecoder` | `JSONDecoder()` |

**Methods**

| Signature | Description |
|-----------|-------------|
| `chat(_:model:)` | Send messages with an optional model name |
| `chat(_:)` | Send a fully constructed `ChatCompletionRequest` |
| `chatStream(_:model:)` | Stream raw `ChatCompletionChunk` tokens |
| `chatStream(_:)` | Stream a fully constructed request |
| `benchmarkTTFT(_:model:)` | Measure time to first visible text for an array of messages |
| `benchmarkTTFT(_:)` | Measure time to first visible text for a full chat request |
| `chatStreamEvents(_:)` | Stream high-level `ChatStreamEvent` values with automatic delta accumulation |
| `chatWithTools(_:)` | Streaming tool execution loop with automatic multi-round handling |
| `chatWithTools(_:) async throws` | Non-streaming tool execution loop returning the final response |
| `listModels(showOnlyAliases:)` | Query cached models on the server |
| `serve(model:)` | Start a local Rapid-MLX server and wait for readiness on macOS |
| `stopServe()` | Stop the local Rapid-MLX server process on macOS |
| `getHealth()` | Get the health status of the server |
| `getSimpleStatus()` | Check if a model is ready and get its name |

### Models

| Type | Description |
|------|-------------|
| `ChatMessage` | A single message with `role`, optional `content`, optional `toolCalls`, and optional `toolCallId` |
| `ChatCompletionRequest` | Request body with `model`, `messages`, optional `tools`, `toolChoice`, and `parallelToolCalls` |
| `ChatCompletionResponse` | Server response containing an array of `choices` |
| `ChatChoice` | A single completion choice with `index`, `message`, and `finishReason` |
| `ChatCompletionChunk` | A single SSE chunk during streaming |
| `TTFTBenchmark` | Timings and first visible text fragment from one streaming request |
| `ChatStreamEvent` | High-level event: `.content`, `.toolCallsReady`, `.finished` |
| `Tool` | A generic tool definition combining schema and an execution closure |
| `ChatCompletionTool` | The low-level JSON payload representation of a tool |
| `FunctionDefinition` | Describes a callable function with `name`, `description`, and `parameters` |
| `ToolCall` | A tool call returned by the model with `id`, `type`, and `function` |
| `FunctionCall` | The `name` and JSON-encoded `arguments` from a tool call |
| `ToolChoice` | Controls tool selection: `.auto`, `.none`, `.required`, `.function(name:)` |
| `JSONValue` | Type-safe recursive enum for arbitrary JSON (used in tool parameter schemas) |

### Convenience helpers

```swift
// Message construction
ChatMessage.system("You are helpful.")
ChatMessage.user("Hello")
ChatMessage.assistant("Hi there")
ChatMessage.toolResult(callId: "call_abc", content: "{...}")

// Response access
response.firstMessage     // ChatMessage?
response.firstText        // String?
response.firstToolCalls   // [ToolCall]?
response.hasToolCalls     // Bool

// Tool call argument decoding
let args: MyArgs = try toolCall.decodedArguments()

// Streaming chunk access
chunk.firstContentToken     // String?
chunk.isFinished            // Bool
chunk.firstToolCallDeltas   // [ToolCallChunkDelta]?
chunk.isToolCallFinish      // Bool
```

### Error handling

```swift
do {
    let response = try await client.chat([.user("Hello")])
} catch let error as RapidMLXError {
    switch error {
    case .invalidBaseURL:
        // Malformed base URL
    case .invalidResponse:
        // Response was not a valid HTTP response
    case .httpError(let statusCode, let body):
        // Server returned a non-2xx status
    case .emptyChoices:
        // Response contained no choices
    case .streamingError(let message):
        // SSE parsing failure
    case .toolCallError(let message):
        // Tool call argument decoding failure
    case .invalidMaximumRounds(let value):
        // `chatWithTools` was given zero or a negative round limit
    case .modelAlreadyServed:
        // A model is already being served by this client
    case .noModelRunning:
        // Attempted to stop a server that isn't running
    case .serverUnavailable:
        // Could not connect to the server
    case .timeout:
        // Request timed out
    case .transport(let error):
        // Underlying network error
    }
}
```

## Testing

`swift test` runs the self-contained unit suite. Tests that require a running
local Rapid-MLX server are opt-in so they do not make CI or offline development
flaky. Start Rapid-MLX first, then run:

```bash
RAPID_MLX_INTEGRATION_TESTS=1 swift test
```

## License

See [LICENSE](LICENSE) for details.
