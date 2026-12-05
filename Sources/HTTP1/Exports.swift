// The parser, chunked decoder and connection state machine live in `HTTP1Wire` so that they also
// build for Embedded Swift. Re-exported: `import HTTP1` provides them as it always has.
@_exported public import HTTP1Wire
