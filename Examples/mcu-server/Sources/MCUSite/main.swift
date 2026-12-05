import MCUServer

let page: StaticString = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>Hello, World!</title>
    </head>
    <body>
      <h1>Hello, World!</h1>
    </body>
    </html>
    """

let port = CommandLine.arguments.dropFirst().first.flatMap { UInt16($0) } ?? 8080
var server = MCUServer(network: try POSIXNetwork(port: port)) { request in
    request.isPath("/") || request.isPath("/index.html") ? .html(page) : MCUResponse(status: .notFound)
}
print("http://127.0.0.1:\(server.network.port)/")
server.run()
