<img src="docs/puppyBanner.png">

# Puppy - Fetch resources via HTTP and HTTPS.

`nimble install puppy`

![Github Actions](https://github.com/treeform/puppy/actions/workflows/build.yml/badge.svg)

[API reference](https://treeform.github.io/puppy)

## About

Puppy makes HTTP requests easy!

With Puppy you can make HTTP requests without needing to pass the `-d:ssl` flag or shipping extra `*.dll`s and `cacerts.pem` on Windows. Puppy avoids these gotchas by using system APIs instead of Nim's HTTP stack.

Some other highlights of Puppy are:

* Supports gzip'ed responses out of the box
* Make an HTTP request using a one-line `proc` call

OS    |  Method
----- | ---------------------------
Win32 | WinHttp WinHttpRequest
macOS | AppKit NSMutableURLRequest
Linux | libcurl easy_perform

*Curently does not support async*

## Easy mode

```nim
echo fetch("http://neverssl.com/")
```

A call to `fetch` will raise PuppyError if the response status code is not 200.

## More request types

Make a basic GET request:

```nim
import puppy

let response = get("https://www.google.com/")
```

Need to pass headers?

```nim
import puppy

let response = get(
  "http://neverssl.com/",
  headers = @[("User-Agent", "Nim 1.0")]
)
```

Easy one-line procs for your favorite verbs:

```nim
discard get(url, headers)
discard post(url, headers, body)
discard put(url, headers, body)
discard patch(url, headers, body)
discard delete(url, headers)
discard head(url, headers)
```

## Working with responses

```nim
Response* = ref object
  headers*: HttpHeaders
  code*: int
  body*: string
```

```nim
import puppy

let response = get("http://www.istrolid.com", @[("Auth", "1")])
echo response.code
echo response.headers
echo response.body.len
```

```nim
import puppy

let body = "{\"json\":true}"

let response = post(
    "http://api.website.com",
    @[("Content-Type", "application/json")],
    body
)
echo response.code
echo response.headers
echo response.body.len
```

## More examples

Using multipart/form-data:

```nim
var entries: seq[MultipartEntry]
entries.add MultipartEntry(
  name: "input_text",
  fileName: "input.txt",
  contentType: "text/plain",
  payload: "foobar"
)
entries.add MultipartEntry(
  name: "options",
  payload: "{\"utf8\":true}"
)

let (contentType, body) = encodeMultipart(entries)

var headers: HttpHeaders
headers["Content-Type"] = contentType

let response = post("Your API endpoint here", headers, body)
```

See the [examples/](https://github.com/treeform/puppy) folder for more examples.

## WebSockets

Puppy also supports synchronous WebSockets (`ws://` and `wss://`) using native platform APIs where available:

Platform | Backend | Minimum version | TLS
--------- | ------- | --------------- | ---
Windows | WinHTTP WebSocket API | Windows 8 | Schannel (system TLS)
macOS | `NSURLSessionWebSocketTask` (pure Nim Objective-C runtime) | macOS 10.15 | System network TLS
Linux (or `-d:puppyLibcurl`) | libcurl WebSocket API (`curl_ws_send`/`curl_ws_recv`) | libcurl **7.86.0+** (system library) | libcurl's TLS backend

No OpenSSL or standalone WebSocket library is required by Puppy itself. Ping/pong frames are handled by the underlying stack. On Linux, the Nim `libcurl` package version and the installed system `libcurl` version are separate: connecting raises `PuppyError` with a clear message if the system libcurl is older than 7.86.0.

Like `fetch`, the WebSocket API is synchronous (Puppy currently does not use `Future`/`async`):

```nim
import puppy

let ws = connect(
  "wss://example.com/socket",
  headers = @[("Authorization", "Bearer token")],
  protocols = @["my-protocol"],
  timeout = 60.0,                       # per-operation timeout in seconds
  maxMessageSize = 16 * 1024 * 1024      # incoming message size limit
)

try:
  echo "negotiated protocol: ", ws.protocol
  ws.send("hello")                      # text message
  ws.send(@[byte 0, 1, 2])              # binary message

  let msg = ws.receive()                # blocks up to timeout
  case msg.kind
  of wsmText:
    echo "text: ", msg.text
  of wsmBinary:
    echo "binary bytes: ", msg.data.len
  of wsmClose:
    echo "closed by peer: ", msg.closeCode, " ", msg.closeReason
finally:
  ws.close(1000, "done")                # idempotent close handshake + cleanup
```

Fragmented messages are reassembled into complete text/binary messages, text messages are validated as UTF-8, and messages larger than `maxMessageSize` close the connection with code 1009. When the peer closes cleanly, `receive` returns a `wsmClose` message and sets `ws.readyState` to `wsClosed`.

## Always use libcurl

You can pass `-d:puppyLibcurl` to force use of `libcurl` even on Windows and macOS. This is useful if for some reason the native OS API is not working.

Libcurl is typically ready-to-use on macOS and Linux. On Windows you'll need to grab the latest libcurl DLL from https://curl.se/windows/, rename it to libcurl.dll, and put it in the same directory as your executable.
