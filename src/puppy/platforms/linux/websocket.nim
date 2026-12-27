import libcurl, puppy/common, puppy/websockettypes, std/[strutils, times, unicode]

when defined(macosx):
  const curlLib = "libcurl(|.4).dylib"
else:
  const curlLib = "libcurl.so(|.4)"

const
  CurleAgain = 81.cint
  CurleGotNothing = 52.cint
  CurlWsText = 1.cint
  CurlWsBinary = 2.cint
  CurlWsCont = 4.cint
  CurlWsClose = 8.cint
  CurlWsPing = 16.cint
  CurlWsPong = 1 shl 6
  InfoActiveSocket = cint(0x00500000 + 44)
  OptConnectTimeoutMs = 156.cint
  OptTimeoutMs = 155.cint
  OptNoSignal = 99.cint
  OptHttpVersion = 84.cint
  CurlHttpVersion11 = 2.clong
  CurlErrorSize = 256
  PollInFlag = 1.cshort
  PollOutFlag = 4.cshort

type
  CurlWsFrame {.importc: "struct curl_ws_frame", header: "<curl/curl.h>".} = object
    age: cint
    flags: cint
    offset: int64
    bytesleft: int64
    len: csize_t

  CurlVersionInfoPrefix = object
    age: cint
    version: cstring
    versionNum: cuint
    host: cstring

  PollFd {.importc: "struct pollfd", header: "<poll.h>".} = object
    fd: cint
    events: cshort
    revents: cshort

  BackendWebSocket* = ref object
    curl: libcurl.PCurl
    errorBuf: string
    timeoutMs: int
    maxMessageSize: int
    readyState*: WebSocketState
    protocol*: string
    closeCode*: int
    closeReason*: string

  HeaderCapture = object
    text: string

proc curlWsSend(
  curl: libcurl.PCurl,
  buffer: pointer,
  buflen: csize_t,
  sent: ptr csize_t,
  fragsize: int64,
  flags: cuint
): cint {.cdecl, importc: "curl_ws_send", dynlib: curlLib.}

proc curlWsRecv(
  curl: libcurl.PCurl,
  buffer: pointer,
  buflen: csize_t,
  received: ptr csize_t,
  meta: ptr ptr CurlWsFrame
): cint {.cdecl, importc: "curl_ws_recv", dynlib: curlLib.}

proc curlEasySetoptRaw(
  curl: libcurl.PCurl,
  option: cint
): libcurl.Code {.cdecl, varargs, importc: "curl_easy_setopt", dynlib: curlLib.}

proc curlEasyGetinfoRaw(
  curl: libcurl.PCurl,
  info: cint
): libcurl.Code {.cdecl, varargs, importc: "curl_easy_getinfo", dynlib: curlLib.}

proc curlEasyStrerrorRaw(code: cint): cstring {.
  cdecl, importc: "curl_easy_strerror", dynlib: curlLib.}

proc curlVersionInfoRaw(age: cint): ptr CurlVersionInfoPrefix {.
  cdecl, importc: "curl_version_info", dynlib: curlLib.}

proc cPoll(fds: ptr PollFd, nfds: cuint, timeout: cint): cint {.
  cdecl, importc: "poll", header: "<poll.h>".}

proc wsHeaderCallback(
  buffer: cstring,
  size: csize_t,
  nitems: csize_t,
  userp: pointer
): csize_t {.cdecl.} =
  let count = size * nitems
  let cap = cast[ptr HeaderCapture](userp)
  let oldLen = cap.text.len
  cap.text.setLen(oldLen + count.int)
  if count > 0:
    copyMem(addr cap.text[oldLen], buffer, count.int)
  result = count

proc libcurlError(code: cint, errorBuf: string): string =
  if errorBuf.len > 0 and errorBuf[0] != '\0':
    result = $errorBuf.cstring
  else:
    result = $curlEasyStrerrorRaw(code)

proc waitSocket(ws: BackendWebSocket, events: cshort, deadline: float64, what: string) =
  var sock: cint = -1
  let infoRes = curlEasyGetinfoRaw(ws.curl, InfoActiveSocket, addr sock)
  if infoRes != libcurl.E_OK or sock < 0:
    raise newException(PuppyError, "Could not get WebSocket socket")
  var pfd = PollFd(fd: sock, events: events, revents: 0)
  while true:
    let remainingMs = int((deadline - epochTime()) * 1000.0)
    if remainingMs <= 0:
      raise newException(PuppyError, "WebSocket " & what & " timed out")
    let timeoutMs = min(remainingMs, 60_000)
    let rc = cPoll(pfd.addr, 1, timeoutMs.cint)
    if rc > 0:
      return
    if rc == 0:
      raise newException(PuppyError, "WebSocket " & what & " timed out")

proc appendChunk(dest: var string, chunk: pointer, count: int) =
  if count == 0:
    return
  let oldLen = dest.len
  dest.setLen(oldLen + count)
  copyMem(addr dest[oldLen], chunk, count)

proc parseClosePayload(payload: string): tuple[code: int, reason: string] =
  if payload.len >= 2:
    result.code = (payload[0].uint8.int shl 8) or payload[1].uint8.int
    result.reason = payload[2 .. ^1]
  else:
    result.code = 1005
    result.reason = ""

proc freeHandle(ws: BackendWebSocket) =
  if ws.curl != nil:
    ws.curl.easy_cleanup()
    ws.curl = nil

proc sendCloseFrame(ws: BackendWebSocket, code: int, reason: string, deadline: float64) =
  if ws.curl == nil:
    return
  var payload = newString(2)
  payload[0] = char((code shr 8) and 0xFF)
  payload[1] = char(code and 0xFF)
  payload.add(reason)
  var offset = 0
  while offset < payload.len:
    var sent: csize_t = 0
    let rc = curlWsSend(
      ws.curl,
      addr payload[offset],
      csize_t(payload.len - offset),
      addr sent,
      0,
      cuint(CurlWsClose)
    )
    if rc == 0.cint:
      if sent == 0:
        break
      offset += sent.int
    elif rc == CurleAgain:
      try:
        ws.waitSocket(PollOutFlag, deadline, "close")
      except PuppyError:
        break
    else:
      break

proc backendConnect*(
  url: Url,
  headers: HttpHeaders,
  protocols: seq[string],
  timeoutMs: int,
  maxMessageSize: int
): BackendWebSocket {.raises: [PuppyError].} =
  let vinfo = curlVersionInfoRaw(0)
  if vinfo == nil or vinfo[].versionNum < cuint(0x075600):
    let found = if vinfo != nil and vinfo[].version != nil: $vinfo[].version else: "unknown"
    raise newException(
      PuppyError,
      "WebSocket over libcurl requires libcurl >= 7.86.0 (found " & found & ")"
    )

  let initRes = libcurl.global_init(libcurl.GLOBAL_DEFAULT)
  if initRes != libcurl.E_OK:
    raise newException(PuppyError, "curl_global_init failed: " & $libcurl.easy_strerror(initRes))

  result = BackendWebSocket(
    curl: libcurl.easy_init(),
    errorBuf: newString(CurlErrorSize),
    timeoutMs: timeoutMs,
    maxMessageSize: maxMessageSize,
    readyState: wsConnecting
  )
  if result.curl == nil:
    raise newException(PuppyError, "curl_easy_init failed")

  var slist: libcurl.Pslist = nil
  var cap: HeaderCapture
  try:
    let urlStr = $url
    var rc = curlEasySetoptRaw(result.curl, libcurl.OPT_URL.int.cint, urlStr.cstring)
    rc = curlEasySetoptRaw(result.curl, libcurl.OPT_CONNECT_ONLY.int.cint, 2.clong)
    if rc != libcurl.E_OK:
      raise newException(PuppyError, "Failed to enable WebSocket connect-only mode")
    discard curlEasySetoptRaw(result.curl, OptNoSignal, 1.clong)
    discard curlEasySetoptRaw(result.curl, OptConnectTimeoutMs, timeoutMs.clong)
    discard curlEasySetoptRaw(result.curl, OptTimeoutMs, timeoutMs.clong)
    discard curlEasySetoptRaw(result.curl, OptHttpVersion, CurlHttpVersion11)
    discard curlEasySetoptRaw(
      result.curl,
      libcurl.OPT_ERRORBUFFER.int.cint,
      result.errorBuf.cstring
    )

    for (k, v) in headers:
      if cmpIgnoreCase(k, "User-Agent") == 0:
        discard curlEasySetoptRaw(
          result.curl, libcurl.OPT_USERAGENT.int.cint, v.cstring
        )
      else:
        let headerLine = k & ": " & v
        slist = libcurl.slist_append(slist, headerLine.cstring)
    if protocols.len > 0:
      let protocolHeader = "Sec-WebSocket-Protocol: " & protocols.join(", ")
      slist = libcurl.slist_append(slist, protocolHeader.cstring)
    if slist != nil:
      discard curlEasySetoptRaw(
        result.curl, libcurl.OPT_HTTPHEADER.int.cint, slist
      )

    discard curlEasySetoptRaw(
      result.curl,
      libcurl.OPT_HEADERFUNCTION.int.cint,
      wsHeaderCallback
    )
    discard curlEasySetoptRaw(
      result.curl,
      libcurl.OPT_HEADERDATA.int.cint,
      cap.addr
    )

    let ret = result.curl.easy_perform()
    libcurl.slist_free_all(slist)
    slist = nil

    if ret != libcurl.E_OK:
      raise newException(
        PuppyError,
        "WebSocket handshake failed: " & libcurlError(ret.int.cint, result.errorBuf)
      )

    var httpCode: uint32 = 0
    discard result.curl.easy_getinfo(libcurl.INFO_RESPONSE_CODE, addr httpCode)
    if httpCode != 101:
      raise newException(
        PuppyError,
        "WebSocket handshake expected HTTP 101, got " & $httpCode
      )

    for line in cap.text.split(CRLF):
      let parts = line.split(":", 1)
      if parts.len == 2 and cmpIgnoreCase(parts[0].strip(), "Sec-WebSocket-Protocol") == 0:
        result.protocol = parts[1].strip()

    var sock: cint = -1
    if curlEasyGetinfoRaw(result.curl, InfoActiveSocket, addr sock) != libcurl.E_OK or sock < 0:
      raise newException(PuppyError, "WebSocket handshake did not yield an active socket")

    result.readyState = wsOpen
  except PuppyError:
    if slist != nil:
      libcurl.slist_free_all(slist)
    result.freeHandle()
    raise
proc backendSend*(ws: BackendWebSocket, message: WebSocketMessage) {.raises: [PuppyError].} =
  if ws.curl == nil or ws.readyState != wsOpen:
    raise newException(PuppyError, "WebSocket is not open")

  var
    payload: string
    binaryPayload: seq[byte]
    flags: cint
  case message.kind
  of wsmText:
    if validateUtf8(message.text) != -1:
      raise newException(PuppyError, "Text WebSocket message is not valid UTF-8")
    payload = message.text
    flags = CurlWsText
  of wsmBinary:
    binaryPayload = message.data
    flags = CurlWsBinary
  of wsmClose:
    raise newException(PuppyError, "Use close() to send a WebSocket close frame")

  let total = if message.kind == wsmText: payload.len else: binaryPayload.len
  var dummy: char = '\0'
  var offset = 0
  let deadline = epochTime() + ws.timeoutMs.float64 / 1000.0
  while true:
    var sent: csize_t = 0
    var basePtr: pointer = addr dummy
    if total > 0:
      if message.kind == wsmText:
        basePtr = addr payload[offset]
      else:
        basePtr = addr binaryPayload[0]
        if offset > 0:
          basePtr = cast[pointer](cast[int](basePtr) + offset)
    let rc = curlWsSend(
      ws.curl,
      basePtr,
      csize_t(total - offset),
      addr sent,
      0,
      cuint(flags)
    )
    if rc == 0.cint:
      offset += sent.int
      if offset >= total:
        break
      if sent == 0:
        ws.waitSocket(PollOutFlag, deadline, "send")
    elif rc == CurleAgain:
      ws.waitSocket(PollOutFlag, deadline, "send")
    else:
      raise newException(
        PuppyError,
        "WebSocket send failed: " & libcurlError(rc, ws.errorBuf)
      )

proc drainControlFrame(ws: BackendWebSocket, bytesleft: int64, deadline: float64) =
  var remaining = bytesleft
  var nread: csize_t
  var meta: ptr CurlWsFrame
  var chunk: array[256, char]
  while remaining > 0:
    nread = 0
    meta = nil
    let rc = curlWsRecv(
      ws.curl, addr chunk[0], csize_t(chunk.len), addr nread, addr meta
    )
    if rc == CurleAgain:
      ws.waitSocket(PollInFlag, deadline, "receive")
      continue
    if rc != 0.cint:
      raise newException(
        PuppyError,
        "WebSocket receive failed: " & libcurlError(rc, ws.errorBuf)
      )
    if meta == nil:
      raise newException(PuppyError, "Missing WebSocket frame metadata")
    remaining = meta[].bytesleft

proc backendReceive*(ws: BackendWebSocket): WebSocketMessage {.raises: [PuppyError].} =
  if ws.curl == nil:
    raise newException(PuppyError, "WebSocket is closed")
  if ws.readyState != wsOpen and ws.readyState != wsConnecting:
    raise newException(PuppyError, "WebSocket is closed")

  let deadline = epochTime() + ws.timeoutMs.float64 / 1000.0
  var
    acc = ""
    isText = false
    haveFirstData = false
    chunk: array[16384, char]

  while true:
    var nread: csize_t = 0
    var meta: ptr CurlWsFrame = nil
    let rc = curlWsRecv(
      ws.curl, addr chunk[0], csize_t(chunk.len), addr nread, addr meta
    )
    if rc == CurleAgain:
      ws.waitSocket(PollInFlag, deadline, "receive")
      continue
    if rc == CurleGotNothing:
      ws.freeHandle()
      ws.readyState = wsClosed
      ws.closeCode = 1006
      return WebSocketMessage(kind: wsmClose, closeCode: 1006, closeReason: "")
    if rc != 0.cint:
      raise newException(
        PuppyError,
        "WebSocket receive failed: " & libcurlError(rc, ws.errorBuf)
      )
    if meta == nil:
      raise newException(PuppyError, "Missing WebSocket frame metadata")

    let flags = meta[].flags
    let bytesleft = meta[].bytesleft

    if (flags and CurlWsClose) != 0:
      var closeBytes = ""
      closeBytes.appendChunk(addr chunk[0], nread.int)
      var remaining = bytesleft
      while remaining > 0:
        var extraRead: csize_t = 0
        var extraMeta: ptr CurlWsFrame = nil
        let extraRc = curlWsRecv(
          ws.curl, addr chunk[0], csize_t(chunk.len), addr extraRead, addr extraMeta
        )
        if extraRc == CurleAgain:
          ws.waitSocket(PollInFlag, deadline, "receive")
          continue
        if extraRc != 0.cint:
          break
        closeBytes.appendChunk(addr chunk[0], extraRead.int)
        if extraMeta == nil:
          break
        remaining = extraMeta[].bytesleft

      let parsed = parseClosePayload(closeBytes)
      ws.closeCode = parsed.code
      ws.closeReason = parsed.reason
      ws.readyState = wsClosing
      sendCloseFrame(ws, parsed.code, parsed.reason, epochTime() + 1.0)
      ws.freeHandle()
      ws.readyState = wsClosed
      return WebSocketMessage(
        kind: wsmClose, closeCode: parsed.code, closeReason: parsed.reason
      )

    if (flags and (CurlWsPing or CurlWsPong)) != 0:
      if bytesleft > 0:
        ws.drainControlFrame(bytesleft, deadline)
      continue

    if (flags and (CurlWsText or CurlWsBinary)) == 0:
      continue

    if not haveFirstData:
      isText = (flags and CurlWsText) != 0
      haveFirstData = true

    if acc.len + nread.int > ws.maxMessageSize:
      ws.readyState = wsClosing
      sendCloseFrame(ws, 1009, "Message too big", epochTime() + 1.0)
      ws.freeHandle()
      ws.readyState = wsClosed
      ws.closeCode = 1009
      raise newException(
        PuppyError,
        "WebSocket message exceeds maximum size of " & $ws.maxMessageSize & " bytes"
      )

    acc.appendChunk(addr chunk[0], nread.int)
    if bytesleft == 0 and (flags and CurlWsCont) == 0:
      if isText:
        if validateUtf8(acc) != -1:
          ws.readyState = wsClosing
          sendCloseFrame(ws, 1007, "Invalid UTF-8", epochTime() + 1.0)
          ws.freeHandle()
          ws.closeCode = 1007
          ws.closeReason = "Invalid UTF-8"
          ws.readyState = wsClosed
          raise newException(PuppyError, "Received WebSocket text message is not valid UTF-8")
        return WebSocketMessage(kind: wsmText, text: move(acc))
      else:
        var data = newSeq[byte](acc.len)
        if acc.len > 0:
          copyMem(addr data[0], addr acc[0], acc.len)
        return WebSocketMessage(kind: wsmBinary, data: move(data))

proc backendClose*(ws: BackendWebSocket, code: int, reason: string) =
  if ws.curl == nil:
    ws.readyState = wsClosed
    return
  if ws.readyState == wsOpen:
    ws.readyState = wsClosing
    sendCloseFrame(ws, code, reason, epochTime() + 2.0)
  ws.freeHandle()
  ws.closeCode = code
  ws.closeReason = reason
  ws.readyState = wsClosed
