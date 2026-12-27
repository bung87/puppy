import puppy/common, puppy/websockettypes

export websockettypes

when defined(windows) and not defined(puppyLibcurl):
  import puppy/platforms/win32/websocket as wsBackend
elif defined(macosx) and not defined(puppyLibcurl):
  import puppy/platforms/macos/websocket as wsBackend
else:
  import puppy/platforms/linux/websocket as wsBackend

type
  WebSocket* = wsBackend.BackendWebSocket
    ## A synchronous WebSocket connection backed by WinHTTP on Windows,
    ## NSURLSessionWebSocketTask on macOS, and libcurl (>= 7.86.0) on Linux.

proc connect*(
  url: string,
  headers: HttpHeaders = emptyHttpHeaders(),
  protocols: seq[string] = @[],
  timeout: float32 = 60,
  maxMessageSize: int = DefaultMaxWebSocketMessageSize
): WebSocket {.raises: [PuppyError].} =
  ## Opens a `ws://` or `wss://` connection and waits for the HTTP Upgrade
  ## handshake to complete. TLS is provided by the underlying OS/libcurl stack,
  ## so OpenSSL is not required by Puppy itself. `timeout` is the per-operation
  ## timeout in seconds, and `maxMessageSize` bounds incoming messages.
  var parsed: Url
  try:
    parsed = parseUrl(url)
  except CatchableError as e:
    raise newException(PuppyError, "Invalid WebSocket URL: " & e.msg, e)
  if parsed.scheme notin ["ws", "wss"]:
    raise newException(PuppyError, "WebSocket URL must use ws:// or wss://")
  if parsed.fragment.len > 0:
    raise newException(PuppyError, "WebSocket URL must not contain a fragment")
  if maxMessageSize <= 0:
    raise newException(PuppyError, "maxMessageSize must be positive")
  let timeoutMs = if timeout <= 0: 60_000 else: max(1, int(timeout * 1000.0))
  result = wsBackend.backendConnect(
    parsed, headers, protocols, timeoutMs, maxMessageSize
  )

proc close*(ws: WebSocket, code: int = 1000, reason: string = "") {.raises: [PuppyError].} =
  ## Initiates a close handshake (or completes a pending one) and releases
  ## backend resources. Idempotent once the socket is closed. The close reason
  ## must be valid UTF-8 of at most 123 bytes.
  if ws.readyState == wsClosed:
    return
  if code < 1000 or code > 4999 or code in [1005, 1006, 1015]:
    raise newException(PuppyError, "Invalid WebSocket close code: " & $code)
  if reason.len > 123:
    raise newException(PuppyError, "WebSocket close reason exceeds 123 bytes")
  wsBackend.backendClose(ws, code, reason)

proc send*(ws: WebSocket, message: WebSocketMessage) {.raises: [PuppyError].} =
  ## Sends a complete text or binary message. Raises `PuppyError` if the socket
  ## is not open, the timeout expires, or a text message is not valid UTF-8.
  if message.kind == wsmClose:
    close(ws, message.closeCode, message.closeReason)
    return
  wsBackend.backendSend(ws, message)

proc send*(ws: WebSocket, text: string) {.raises: [PuppyError].} =
  ## Sends a text message.
  send(ws, WebSocketMessage(kind: wsmText, text: text))

proc send*(ws: WebSocket, data: seq[byte]) {.raises: [PuppyError].} =
  ## Sends a binary message.
  send(ws, WebSocketMessage(kind: wsmBinary, data: data))

proc receive*(ws: WebSocket): WebSocketMessage {.raises: [PuppyError].} =
  ## Blocks until a complete text, binary, or close message arrives.
  ## Ping/pong control frames are handled by the underlying stack and are not
  ## returned. When the peer closes cleanly, returns `wsmClose` and sets
  ## `ws.readyState` to `wsClosed`. Raises `PuppyError` on timeout or failure.
  result = wsBackend.backendReceive(ws)
