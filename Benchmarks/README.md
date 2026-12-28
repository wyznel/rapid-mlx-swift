# Swift client benchmarks

For live time to first token (TTFT) from a Swift app, call
[`RapidMLXClient.benchmarkTTFT`](../README.md#measuring-time-to-first-token).
The offline replay below measures complete responses and excludes model generation.

The mixed replay took **11.9% less time** on this Mac. It runs a text chat followed by a tool chat with 256 argument fragments. The long tool stress case is measured separately. The benchmark uses an in-memory URLProtocol to supply SSE responses to URLSession. It includes request encoding, mock request decoding, event delivery, tool execution and response assembly. It excludes real network delays and model inference.

## Measurements

Times are milliseconds per operation. Baseline source was the working tree at the start of the review (9eaa653 with local documentation edits). Both builds used Swift 6.4 on Apple Silicon with the same benchmark source and optimization settings. Each process warms up each workload once and reports the median of nine samples. The table shows the median of five process runs per build, alternating builds. Ratios use unrounded times.

| Workload | Before (ms) | After (ms) | Speedup |
| --- | ---: | ---: | ---: |
| Convert 8 native tool schemas | 0.225914 | 0.001913 | 118× |
| Assemble 16 argument fragments | 0.002792 | 0.000833 | 3.35× |
| Assemble 256 argument fragments | 0.123387 | 0.006008 | 20.5× |
| Assemble 1,024 argument fragments | 1.649375 | 0.021358 | 77.2× |
| Assemble 4,096 argument fragments | 25.264292 | 0.084792 | 298× |
| Assemble 4,096 text fragments | 0.078103 | 0.058910 | 1.33× |
| Decode 1,024 SSE lines | 4.010 | 4.017 | ~1.00× |
| Text replay | 7.284 | 6.829 | 1.07× |
| Tool replay, 256 argument fragments | 10.879 | 9.274 | 1.17× |
| Tool replay, 4,096 argument fragments | 47.196 | 35.788 | 1.32× |
| **Mixed replay** | **17.743** | **15.633** | **1.135×** |

Each replay produces 1,024 four-byte text fragments. A tool replay first supplies eight tools, streams one call to an echo tool, and sends its result in a follow-up request. Fragment counts exclude JSON framing. The mixed row times the two chats together. Individual operations overlap in the original pipeline, so adding the microbenchmark savings would overstate the benefit.

Previously, each tool argument fragment could copy the growing array of earlier fragments. The client now mutates the dictionary entry in place and appends directly to strings. Increasing fragment count fourfold from 1,024 to 4,096 increased assembly time roughly 15× before and 4× after. The schema change avoids serializing and reparsing native JSON values. Custom Codable schemas still use the original conversion.

## Run locally

From the repository root on macOS, compile the benchmark with the client sources to allow measurement of internal functions. No server is needed.

```sh
bench_dir=$(mktemp -d)
swiftc -swift-version 6 -O -whole-module-optimization -parse-as-library \
  Sources/RapidMLX/*.swift Sources/RapidMLX/Extensions/*.swift \
  Benchmarks/Streaming.swift -o "$bench_dir/streaming"
"$bench_dir/streaming"
```

To compare another revision, compile the same benchmark file against that revision's source directory. The timings are observations for these workloads. Model generation and time to first token require separate measurements with a live server.
