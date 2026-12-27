import puppy/common, puppy/websockettypes, utils, windefs, std/[strutils, times, unicode]

const
  AccessTypeDefaultProxy = 2.DWORD
  AccessTypeAutomaticProxy = 4.DWORD
  ErrorInvalidParameter = 87.DWORD
  ErrorWinHttpTimeout = 12002.DWORD
  OptionUpgradeToWebSocket = 114.DWORD
  OptionWebSocketCloseTimeout = 115.DWORD
  WinHttpQueryCustom = 65535.DWORD
  WaitObject0 = 0.DWORD
  WaitTimeout = 258.DWORD
  Infinite = DWORD(-1)

  BufferBinaryMessage = 0.cint
  BufferBinaryFragment = 1.cint
  BufferUtf8Message = 2.cint
  BufferUtf8Fragment = 3.cint
  BufferClose = 4.cint

{.push importc, stdcall.}

proc WinHttpWebSocketCompleteUpgrade*(
  hRequest: HINTERNET,
  pContext: DWORD_PTR
): HINTERNET {.dynlib: "winhttp".}

proc WinHttpWebSocketSend*(
  hWebSocket: HINTERNET,
  eBufferType: cint,
  pvBuffer: pointer,
  dwBufferLength: DWORD
): DWORD {.dynlib: "winhttp".}

proc WinHttpWebSocketReceive*(
  hWebSocket: HINTERNET,
  pvBuffer: pointer,
  dwBufferLength: DWORD,
  pdwBytesRead: ptr DWORD,
  peBufferType: ptr cint
): DWORD {.dynlib: "winhttp".}

proc WinHttpWebSocketClose*(
  hWebSocket: HINTERNET,
  usStatus: uint16,
  pvReason: pointer,
  dwReasonLength: DWORD
): DWORD {.dynlib: "winhttp".}

proc WinHttpWebSocketQueryCloseStatus*(
  hWebSocket: HINTERNET,
  pusStatus: ptr uint16,
  pvBuffer: pointer,
  dwBufferLength: DWORD,
  pdwBufferLength: ptr DWORD
): DWORD {.dynlib: "winhttp".}

proc CreateEventW(
  lpEventAttributes: pointer,
  bManualReset: BOOL,
  bInitialState: BOOL,
  lpName: LPCWSTR
): pointer {.dynlib: "kernel32".}

proc SetEvent(hEvent: pointer): BOOL {.dynlib: "kernel32".}

proc ResetEvent(hEvent: pointer): BOOL {.dynlib: "kernel32".}

proc WaitForSingleObject(
  hHandle: pointer,
  dwMilliseconds: DWORD
): DWORD {.dynlib: "kernel32".}

proc WaitForMultipleObjects(
  nCount: DWORD,
  lpHandles: ptr pointer,
  bWaitAll: BOOL,
  dwMilliseconds: DWORD
): DWORD {.dynlib: "kernel32".}

proc CloseHandle(hObject: pointer): BOOL {.dynlib: "kernel32".}

proc CreateThread(
  lpThreadAttributes: pointer,
  dwStackSize: csize_t,
  lpStartAddress: pointer,
  lpParameter: pointer,
  dwCreationFlags: DWORD,
  lpThreadId: ptr DWORD
): pointer {.dynlib: "kernel32".}

{.pop.}

type
  RecvState = object
    hWebSocket: HINTERNET
    cmdEvent, doneEvent, stopEvent: pointer
    bytesRead: DWORD
    bufferType: cint
    errorCode: DWORD
    chunk: array[16384, char]

  BackendWebSocket* = ref object
    hSession, hConnect, hRequest, hWebSocket: HINTERNET
    maxMessageSize: int
    timeoutMs: int
    readyState*: WebSocketState
    protocol*: string
    closeCode*: int
    closeReason*: string
    recvState: ptr RecvState
    readerThread: pointer
    recvPending: bool

proc recvThreadProc(param: pointer): DWORD {.stdcall.} =
  let st = cast[ptr RecvState](param)
  var handles = [st.cmdEvent, st.stopEvent]
  while true:
    if WaitForMultipleObjects(2, addr handles[0], 0, Infinite) != WaitObject0:
      break
    if WaitForSingleObject(st.stopEvent, 0) == WaitObject0:
      break
    st.bytesRead = 0
    st.bufferType = 0
    st.errorCode = WinHttpWebSocketReceive(
      st.hWebSocket,
      addr st.chunk[0],
      st.chunk.len.DWORD,
      addr st.bytesRead,
      addr st.bufferType
    )
    discard SetEvent(st.doneEvent)
  return 0

proc startReader(ws: BackendWebSocket) {.raises: [PuppyError].} =
  if ws.recvState != nil:
    return
  let st = cast[ptr RecvState](alloc0(sizeof(RecvState)))
  if st == nil:
    raise newException(PuppyError, "Failed to allocate WebSocket receive state")
  st.hWebSocket = ws.hWebSocket
  st.cmdEvent = CreateEventW(nil, 0, 0, nil)
  st.doneEvent = CreateEventW(nil, 0, 0, nil)
  st.stopEvent = CreateEventW(nil, 1, 0, nil)
  if st.cmdEvent == nil or st.doneEvent == nil or st.stopEvent == nil:
    let err = GetLastError()
    if st.cmdEvent != nil:
      discard CloseHandle(st.cmdEvent)
    if st.doneEvent != nil:
      discard CloseHandle(st.doneEvent)
    if st.stopEvent != nil:
      discard CloseHandle(st.stopEvent)
    dealloc(st)
    raise newException(
      PuppyError, "Failed to create WebSocket receive events: " & $err
    )
  let threadHandle = CreateThread(
    nil, 0, cast[pointer](recvThreadProc), st, 0, nil
  )
  if threadHandle == nil:
    let err = GetLastError()
    discard CloseHandle(st.cmdEvent)
    discard CloseHandle(st.doneEvent)
    discard CloseHandle(st.stopEvent)
    dealloc(st)
    raise newException(
      PuppyError, "Failed to create WebSocket receive thread: " & $err
    )
  ws.recvState = st
  ws.readerThread = threadHandle

proc stopReader(ws: BackendWebSocket) =
  let st = ws.recvState
  if st == nil:
    return
  discard SetEvent(st.stopEvent)
  if ws.readerThread != nil:
    discard WaitForSingleObject(ws.readerThread, Infinite)
    discard CloseHandle(ws.readerThread)
    ws.readerThread = nil
  discard CloseHandle(st.cmdEvent)
  discard CloseHandle(st.doneEvent)
  discard CloseHandle(st.stopEvent)
  dealloc(st)
  ws.recvState = nil
  ws.recvPending = false

proc cleanupHandles(ws: BackendWebSocket) =
  stopReader(ws)
  if ws.hWebSocket != nil:
    discard WinHttpCloseHandle(ws.hWebSocket)
    ws.hWebSocket = nil
  if ws.hRequest != nil:
    discard WinHttpCloseHandle(ws.hRequest)
    ws.hRequest = nil
  if ws.hConnect != nil:
    discard WinHttpCloseHandle(ws.hConnect)
    ws.hConnect = nil
  if ws.hSession != nil:
    discard WinHttpCloseHandle(ws.hSession)
    ws.hSession = nil

proc backendClose*(ws: BackendWebSocket, code: int, reason: string) =
  if ws.readyState == wsClosed:
    cleanupHandles(ws)
    return
  if ws.hWebSocket != nil and ws.readyState == wsOpen:
    ws.readyState = wsClosing
    let p = if reason.len > 0: cast[pointer](reason.cstring) else: nil
    discard WinHttpWebSocketClose(ws.hWebSocket, code.uint16, p, reason.len.DWORD)
  ws.closeCode = code
  ws.closeReason = reason
  cleanupHandles(ws)
  ws.readyState = wsClosed

proc appendBytes(dest: var string, src: pointer, n: int) =
  if n <= 0:
    return
  let oldLen = dest.len
  dest.setLen(oldLen + n)
  copyMem(addr dest[oldLen], src, n)

proc backendConnect*(
  url: Url,
  headers: HttpHeaders,
  protocols: seq[string],
  timeoutMs: int,
  maxMessageSize: int
): BackendWebSocket {.raises: [PuppyError].} =
  result = BackendWebSocket(
    readyState: wsConnecting,
    maxMessageSize: maxMessageSize,
    timeoutMs: timeoutMs
  )

  let userAgent = if headers["user-agent"].len > 0: headers["user-agent"] else: "Puppy"
  let wideUserAgent = userAgent.wstr()
  var hSession = WinHttpOpen(
    cast[ptr WCHAR](wideUserAgent[0].unsafeAddr),
    AccessTypeAutomaticProxy,
    nil,
    nil,
    0
  )
  if hSession == nil and GetLastError() == ErrorInvalidParameter:
    hSession = WinHttpOpen(
      cast[ptr WCHAR](wideUserAgent[0].unsafeAddr),
      AccessTypeDefaultProxy,
      nil,
      nil,
      0
    )
  if hSession == nil:
    raise newException(PuppyError, "WinHttpOpen error: " & $GetLastError())
  result.hSession = hSession

  try:
    let ms = timeoutMs.int32
    if WinHttpSetTimeouts(hSession, ms, ms, ms, ms) == 0:
      raise newException(
        PuppyError, "WinHttpSetTimeouts error: " & $GetLastError()
      )

    var port: INTERNET_PORT
    if url.port != "":
      try:
        let p = parseInt(url.port)
        if p < 1 or p > 65535:
          raise newException(PuppyError, "Invalid WebSocket port")
        port = p.uint16
      except ValueError as e:
        raise newException(PuppyError, "Invalid WebSocket port", e)
    elif url.scheme == "wss":
      port = 443
    else:
      port = 80

    let wideHostname = url.hostname.wstr()
    let hConnect = WinHttpConnect(
      hSession, cast[ptr WCHAR](wideHostname[0].unsafeAddr), port, 0
    )
    if hConnect == nil:
      raise newException(PuppyError, "WinHttpConnect error: " & $GetLastError())
    result.hConnect = hConnect

    var objectName = url.path
    if objectName == "":
      objectName = "/"
    if url.query.len > 0:
      objectName &= "?" & $url.query
    let wideObjectName = objectName.wstr()
    let verb = "GET".wstr()

    var openFlags: DWORD
    if url.scheme == "wss":
      openFlags = openFlags or WINHTTP_FLAG_SECURE

    let hRequest = WinHttpOpenRequest(
      hConnect,
      cast[ptr WCHAR](verb[0].unsafeAddr),
      cast[ptr WCHAR](wideObjectName[0].unsafeAddr),
      nil,
      nil,
      nil,
      openFlags
    )
    if hRequest == nil:
      raise newException(
        PuppyError, "WinHttpOpenRequest error: " & $GetLastError()
      )
    result.hRequest = hRequest

    if WinHttpSetOption(hRequest, OptionUpgradeToWebSocket, nil, 0) == 0:
      raise newException(
        PuppyError, "Failed to set WebSocket upgrade option: " & $GetLastError()
      )

    var headerBlock = ""
    for (k, v) in headers:
      if cmpIgnoreCase(k, "user-agent") != 0:
        headerBlock &= k & ": " & v & CRLF
    if protocols.len > 0:
      headerBlock &= "Sec-WebSocket-Protocol: " & protocols.join(", ") & CRLF
    if headerBlock.len > 0:
      let wideHeaders = headerBlock.wstr()
      if WinHttpAddRequestHeaders(
        hRequest,
        cast[ptr WCHAR](wideHeaders[0].unsafeAddr),
        -1,
        (WINHTTP_ADDREQ_FLAG_ADD or WINHTTP_ADDREQ_FLAG_REPLACE).DWORD
      ) == 0:
        raise newException(
          PuppyError, "WinHttpAddRequestHeaders error: " & $GetLastError()
        )

    if WinHttpSendRequest(hRequest, nil, 0, nil, 0, 0, 0) == 0:
      raise newException(PuppyError, "WinHttpSendRequest error: " & $GetLastError())
    if WinHttpReceiveResponse(hRequest, nil) == 0:
      raise newException(
        PuppyError, "WinHttpReceiveResponse error: " & $GetLastError()
      )

    var statusCode: DWORD
    var statusSize = sizeof(DWORD).DWORD
    if WinHttpQueryHeaders(
      hRequest,
      WINHTTP_QUERY_STATUS_CODE or WINHTTP_QUERY_FLAG_NUMBER,
      nil,
      addr statusCode,
      addr statusSize,
      nil
    ) == 0:
      raise newException(
        PuppyError, "WinHttpQueryHeaders status error: " & $GetLastError()
      )
    if statusCode != 101:
      raise newException(
        PuppyError, "WebSocket handshake expected HTTP 101, got " & $statusCode
      )

    let protocolName = "Sec-WebSocket-Protocol".wstr()
    var protoBytes: DWORD = 0
    discard WinHttpQueryHeaders(
      hRequest,
      WinHttpQueryCustom,
      cast[ptr WCHAR](protocolName[0].unsafeAddr),
      nil,
      addr protoBytes,
      nil
    )
    if protoBytes > 0 and GetLastError() == ERROR_INSUFFICIENT_BUFFER:
      var protoBuf = newString(protoBytes.int)
      if WinHttpQueryHeaders(
        hRequest,
        WinHttpQueryCustom,
        cast[ptr WCHAR](protocolName[0].unsafeAddr),
        addr protoBuf[0],
        addr protoBytes,
        nil
      ) != 0:
        result.protocol = $cast[ptr WCHAR](addr protoBuf[0])

    let hWebSocket = WinHttpWebSocketCompleteUpgrade(hRequest, 0)
    if hWebSocket == nil:
      raise newException(
        PuppyError, "WinHttpWebSocketCompleteUpgrade error: " & $GetLastError()
      )
    result.hWebSocket = hWebSocket
    var closeTimeout: DWORD = 3000
    if WinHttpSetOption(
      hWebSocket,
      OptionWebSocketCloseTimeout,
      addr closeTimeout,
      sizeof(DWORD).DWORD
    ) == 0:
      raise newException(
        PuppyError,
        "Failed to set WebSocket close timeout: " & $GetLastError()
      )
    result.readyState = wsOpen
  except PuppyError:
    backendClose(result, 1006, "")
    raise

proc backendSend*(ws: BackendWebSocket, message: WebSocketMessage) {.raises: [PuppyError].} =
  if ws.hWebSocket == nil or ws.readyState != wsOpen:
    raise newException(PuppyError, "WebSocket is not open")

  case message.kind
  of wsmText:
    if validateUtf8(message.text) != -1:
      raise newException(PuppyError, "Text WebSocket message is not valid UTF-8")
    let p = if message.text.len > 0: cast[pointer](message.text.cstring) else: nil
    let rc = WinHttpWebSocketSend(
      ws.hWebSocket, BufferUtf8Message, p, message.text.len.DWORD
    )
    if rc != 0:
      raise newException(PuppyError, "WinHttpWebSocketSend error: " & $rc)
  of wsmBinary:
    let p = if message.data.len > 0: cast[pointer](addr message.data[0]) else: nil
    let rc = WinHttpWebSocketSend(
      ws.hWebSocket, BufferBinaryMessage, p, message.data.len.DWORD
    )
    if rc != 0:
      raise newException(PuppyError, "WinHttpWebSocketSend error: " & $rc)
  of wsmClose:
    raise newException(PuppyError, "Use close() to close a WebSocket")

proc backendReceive*(ws: BackendWebSocket): WebSocketMessage {.raises: [PuppyError].} =
  if ws.hWebSocket == nil or ws.readyState != wsOpen:
    raise newException(PuppyError, "WebSocket is closed")
  startReader(ws)
  let
    st = ws.recvState
    deadline = epochTime() + ws.timeoutMs.float64 / 1000.0
  var
    acc = ""
    isText = false
    haveFirst = false

  while true:
    if not ws.recvPending:
      discard ResetEvent(st.doneEvent)
      ws.recvPending = true
      discard SetEvent(st.cmdEvent)
    let remainingMs = int((deadline - epochTime()) * 1000.0)
    if remainingMs <= 0:
      raise newException(PuppyError, "WebSocket receive timed out")
    let waitRc = WaitForSingleObject(st.doneEvent, remainingMs.DWORD)
    if waitRc == WaitTimeout:
      raise newException(PuppyError, "WebSocket receive timed out")
    if waitRc != WaitObject0:
      raise newException(
        PuppyError, "WaitForSingleObject error: " & $GetLastError()
      )
    ws.recvPending = false

    let
      rc = st.errorCode
      bytesRead = st.bytesRead
      bufferType = st.bufferType
    if rc != 0:
      raise newException(
        PuppyError,
        (if rc == ErrorWinHttpTimeout: "WebSocket receive timed out"
         else: "WinHttpWebSocketReceive error: " & $rc)
      )

    if bufferType == BufferClose:
      var code: uint16 = 1000
      var reasonBuf: array[123, char]
      var reasonCapacity: DWORD = sizeof(reasonBuf).DWORD
      var reasonLen: DWORD = 0
      var reason = ""
      if WinHttpWebSocketQueryCloseStatus(
        ws.hWebSocket, addr code, addr reasonBuf[0], reasonCapacity, addr reasonLen
      ) == 0 and reasonLen <= reasonCapacity:
        reason.appendBytes(addr reasonBuf[0], reasonLen.int)
        while reason.len > 0 and reason[^1] == '\0':
          reason.setLen(reason.len - 1)
      backendClose(ws, code.int, reason)
      return WebSocketMessage(
        kind: wsmClose, closeCode: code.int, closeReason: reason
      )

    let isTextChunk = bufferType in [BufferUtf8Message, BufferUtf8Fragment]
    let isBinaryChunk = bufferType in [BufferBinaryMessage, BufferBinaryFragment]
    if not isTextChunk and not isBinaryChunk:
      continue
    if not haveFirst:
      isText = isTextChunk
      haveFirst = true

    if acc.len + bytesRead.int > ws.maxMessageSize:
      backendClose(ws, 1009, "Message too big")
      raise newException(PuppyError, "WebSocket message exceeds maximum size")

    acc.appendBytes(addr st.chunk[0], bytesRead.int)
    let isFinal = bufferType in [BufferUtf8Message, BufferBinaryMessage]
    if isFinal:
      if isText:
        if validateUtf8(acc) != -1:
          backendClose(ws, 1007, "Invalid UTF-8")
          raise newException(
            PuppyError, "Received WebSocket text message is not valid UTF-8"
          )
        return WebSocketMessage(kind: wsmText, text: move(acc))
      else:
        var data = newSeq[byte](acc.len)
        if acc.len > 0:
          copyMem(addr data[0], addr acc[0], acc.len)
        return WebSocketMessage(kind: wsmBinary, data: move(data))
