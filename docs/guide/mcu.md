# Microcontrollers

`MCUServer` is a small HTTP/1.1 server that builds for Embedded Swift. It is meant for the ESP32-C5
and ESP32-C6 (both `riscv32imac`). It uses the same parser and connection state machine as the full
server (`HTTPWire` and `HTTP1Wire`), but none of its `async` code, files or TLS.

**Status:** it runs on a Mac, and the portable targets compile for RISC-V. It has not run on a board
yet: that needs an `MCUNetwork` over lwIP and an ESP-IDF project, which are not written.

```swift
import MCUServer

// POSIXNetwork is for a Mac or Linux, and listens on loopback only.
var server = MCUServer(network: try POSIXNetwork(port: 8080)) { request in
    request.isPath("/") ? .html("<h1>Hello, World!</h1>") : MCUResponse(status: .notFound)
}
server.run()
```

`Examples/mcu-server` is this program. `server.poll(timeoutMilliseconds:)` does one round of work
instead of taking over the thread.

## What it does and doesn't do

- `GET`, `HEAD` and any other method, keep-alive, pipelining, timeouts.
- A page given as a string literal is sent from where the linker put it, not copied to the heap.
- Request bodies are not read. The handler still runs, and the connection closes after the response.
- No TLS, so use it only on a network you trust. No chunked responses, `date` field or
  percent-decoding of paths.
- The handler runs on the server's only thread. While it runs, no other connection makes progress.

## Memory

`MCUServerConfiguration` sets the limits. Each connection permanently holds `maxHeadBytes` (2 KB) and
an index of `maxHeaderCount` (32) fields. There are `maxConnections` (4) of them. When all are taken
and another client is waiting, the connection that has been idle longest is closed.

## Checking the Embedded build

```bash
scripts/check-embedded.sh
```

This compiles the three targets, and a small program that uses them, for `riscv32`. Run it after
changing any of them: the Mac build accepts code that Embedded Swift does not.

## Porting

Implement `MCUNetwork`: non-blocking `accept`, `receive`, `send` and `close`, a `wait` that blocks on
readiness, and a clock. `POSIXNetwork` is the model. lwIP has the same socket calls.
