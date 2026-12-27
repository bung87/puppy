import puppy/common, puppy/websockettypes
import std/[locks, strutils, times, unicode]

{.passL: "-framework Foundation".}

const
  NsUtf8Encoding = 4.uint
  MsgTypeText = 1.clong
  AssocPolicyAssign = 0.cuint

type
  BridgeNodeObj = object
    next: ptr BridgeNodeObj
    kind: cint # 1 text, 2 binary, 3 close, 4 error
    data: pointer
    len: csize_t
    code: cint
  BridgeNode = ptr BridgeNodeObj

  DispatchSemaphore = distinct pointer

  BridgeContext = object
    mtx: Lock
    head, tail: BridgeNode
    openSem, msgSem, sendSem: DispatchSemaphore
    session, task, delegate, queue: pointer
    protocolBuf: array[256, char]
    openErrBuf: array[512, char]
    sendErrBuf: array[512, char]
    terminalErrBuf: array[512, char]
    openState: cint # 0 pending, 1 open, 2 failed
    closed: cint
    closeEnqueued: cint
    terminalFailed: cint
    sendDone: cint
    sendFailed: cint
    recvBlock, sendBlock: pointer

  BlockDescriptor = object
    reserved: culong
    size: culong
    copyFn: proc(dst, src: pointer) {.cdecl.}
    disposeFn: proc(src: pointer) {.cdecl.}

  WsBoxData = object
    ctx: ptr BridgeContext
  WsBox = ref WsBoxData

  ReceiveBlockObj = object
    isa: pointer
    flags: cint
    reserved: cint
    invoke: pointer
    descriptor: ptr BlockDescriptor
    box: WsBox

  SendBlockObj = object
    isa: pointer
    flags: cint
    reserved: cint
    invoke: pointer
    descriptor: ptr BlockDescriptor
    box: WsBox

  RawBoxBlock = object
    isa: pointer
    flags: cint
    reserved: cint
    invoke: pointer
    descriptor: pointer
    box: pointer

  ObjcImp = proc(self: pointer, cmd: pointer): pointer {.cdecl, varargs.}

  BackendWebSocket* = ref object
    box: WsBox
    timeoutMs: int
    maxMessageSize: int
    readyState*: WebSocketState
    protocol*: string
    closeCode*: int
    closeReason*: string

proc freeCtxMemory(ctx: ptr BridgeContext) {.raises: [].}

proc `=destroy`(b: var WsBoxData) {.raises: [].} =
  if b.ctx != nil:
    freeCtxMemory(b.ctx)
    b.ctx = nil

var
  ctxAssocKey: byte = 0
  delegateClass: pointer

proc cMalloc(size: csize_t): pointer {.importc: "malloc", header: "<stdlib.h>".}
proc cFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}
proc cSnprintf(buf: cstring, size: csize_t, fmt: cstring): cint {.varargs, cdecl, importc: "snprintf", header: "<stdio.h>".}

type ObjcSEL = pointer

proc sel_registerNameRaw(s: cstring): ObjcSEL {.
  cdecl, dynlib: "libobjc.dylib", importc: "sel_registerName".}
proc classAddMethodRaw(
  cls: pointer, name: ObjcSEL, imp: ObjcImp, types: cstring
): bool {.cdecl, dynlib: "libobjc.dylib", importc: "class_addMethod".}
proc blockCopyRaw(blockPtr: pointer): pointer {.
  cdecl, importc: "_Block_copy", dynlib: "libSystem.B.dylib".}

proc objcMsgSendRaw() {.cdecl, dynlib: "libobjc.dylib", importc: "objc_msgSend".}
proc objcGetClassRaw(name: cstring): pointer {.
  cdecl, dynlib: "libobjc.dylib", importc: "objc_getClass".}
proc objcSetAssoc(obj, key, value: pointer, policy: cuint) {.
  cdecl, dynlib: "libobjc.dylib", importc: "objc_setAssociatedObject".}
proc objcGetAssoc(obj, key: pointer): pointer {.
  cdecl, dynlib: "libobjc.dylib", importc: "objc_getAssociatedObject".}
proc objcAllocClassPair(
  super: pointer, name: cstring, extra: csize_t
): pointer {.importc: "objc_allocateClassPair", dynlib: "libobjc.dylib".}
proc objcRegClassPair(cls: pointer) {.
  importc: "objc_registerClassPair", dynlib: "libobjc.dylib".}

proc dispatchSemaphoreCreate(value: clong): DispatchSemaphore {.
  importc: "dispatch_semaphore_create", header: "<dispatch/dispatch.h>".}
proc dispatchSemaphoreSignal(s: DispatchSemaphore): clong {.
  importc: "dispatch_semaphore_signal", header: "<dispatch/dispatch.h>".}
proc dispatchSemaphoreWait(s: DispatchSemaphore, timeout: uint64): clong {.
  importc: "dispatch_semaphore_wait", header: "<dispatch/dispatch.h>".}
proc dispatchTime(whenVal: uint64, delta: int64): uint64 {.
  importc: "dispatch_time", header: "<dispatch/dispatch.h>".}
proc dispatchRelease(obj: pointer) {.
  importc: "dispatch_release", header: "<dispatch/dispatch.h>".}

proc sel(name: cstring): ObjcSEL =
  sel_registerNameRaw(name)

proc msg0(self: pointer, s: cstring): pointer {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL): pointer {.cdecl, raises: [].}](objcMsgSendRaw)(
    self, sel(s)
  )

proc msg0l(self: pointer, s: cstring): clong {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL): clong {.cdecl, raises: [].}](objcMsgSendRaw)(
    self, sel(s)
  )

proc msg0u(self: pointer, s: cstring): uint {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL): uint {.cdecl, raises: [].}](objcMsgSendRaw)(
    self, sel(s)
  )

proc msg1u(self: pointer, s: cstring, a: uint): uint {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL, a: uint): uint {.cdecl, raises: [].}](
    objcMsgSendRaw)(self, sel(s), a)

proc msg1p(self: pointer, s: cstring, a: pointer): pointer {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL, a: pointer): pointer {.cdecl, raises: [].}](
    objcMsgSendRaw)(self, sel(s), a)

proc msg2p(self: pointer, s: cstring, a, b: pointer): pointer {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL, a, b: pointer): pointer {.cdecl, raises: [].}](
    objcMsgSendRaw)(self, sel(s), a, b)

proc msg3p(self: pointer, s: cstring, a, b, c: pointer): pointer {.inline.} =
  cast[
    proc(o: pointer, cmd: ObjcSEL, a, b, c: pointer): pointer {.cdecl, raises: [].}
  ](objcMsgSendRaw)(self, sel(s), a, b, c)

proc void0(self: pointer, s: cstring) {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL) {.cdecl, raises: [].}](objcMsgSendRaw)(
    self, sel(s)
  )

proc void1l(self: pointer, s: cstring, a: clong) {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL, a: clong) {.cdecl, raises: [].}](
    objcMsgSendRaw)(self, sel(s), a)

proc void1p(self: pointer, s: cstring, a: pointer) {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL, a: pointer) {.cdecl, raises: [].}](
    objcMsgSendRaw)(self, sel(s), a)

proc void2p(self: pointer, s: cstring, a, b: pointer) {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL, a, b: pointer) {.cdecl, raises: [].}](
    objcMsgSendRaw)(self, sel(s), a, b)

proc void1d(self: pointer, s: cstring, a: float64) {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL, a: float64) {.cdecl, raises: [].}](
    objcMsgSendRaw)(self, sel(s), a)

proc voidLp(self: pointer, s: cstring, code: clong, a: pointer) {.inline.} =
  cast[proc(o: pointer, cmd: ObjcSEL, code: clong, a: pointer) {.cdecl, raises: [].}](
    objcMsgSendRaw)(self, sel(s), code, a)

proc newAutoreleasePool(): pointer {.inline.} =
  msg0(msg0(objcGetClassRaw("NSAutoreleasePool"), "alloc"), "init")

proc drainPool(pool: pointer) {.inline.} =
  void0(pool, "drain")

proc makeData(bytes: pointer, len: int): pointer {.inline.} =
  cast[
    proc(o: pointer, cmd: ObjcSEL, b: pointer, n: uint): pointer {.cdecl, raises: [].}
  ](objcMsgSendRaw)(
    objcGetClassRaw("NSData"), sel("dataWithBytes:length:"), bytes, uint(len)
  )

proc makeString(s: string): pointer {.inline.} =
  let bytesPtr = if s.len > 0: cast[pointer](unsafeAddr s[0]) else: nil
  let allocNs = msg0(objcGetClassRaw("NSString"), "alloc")
  let ns = cast[proc(
    o: pointer, cmd: ObjcSEL, b: pointer, n: uint, enc: uint
  ): pointer {.cdecl, raises: [].}](objcMsgSendRaw)(
    allocNs,
    sel("initWithBytes:length:encoding:"),
    bytesPtr,
    uint(s.len),
    NsUtf8Encoding
  )
  result = msg0(ns, "autorelease")

proc utf8CStr(nsstr: pointer): cstring {.inline.} =
  if nsstr == nil:
    return nil
  result = cast[cstring](msg0(nsstr, "UTF8String"))

proc copyToFixed512(dst: var array[512, char], src: cstring) =
  zeroMem(dst.addr, dst.len)
  if src == nil:
    return
  var i = 0
  while i < dst.len - 1 and src[i] != '\0':
    dst[i] = src[i]
    inc i
  dst[i] = '\0'

proc copyToFixed256(dst: var array[256, char], src: cstring) =
  zeroMem(dst.addr, dst.len)
  if src == nil:
    return
  var i = 0
  while i < dst.len - 1 and src[i] != '\0':
    dst[i] = src[i]
    inc i
  dst[i] = '\0'

proc fixedToString(src: openArray[char]): string =
  var n = 0
  while n < src.len and src[n] != '\0':
    inc n
  result.setLen(n)
  if n > 0:
    copyMem(addr result[0], unsafeAddr src[0], n)

proc bytesToString(src: pointer, len: csize_t): string =
  let n = int(len)
  result.setLen(n)
  if n > 0 and src != nil:
    copyMem(addr result[0], src, n)

proc newNode(kind: cint): BridgeNode {.inline.} =
  result = cast[BridgeNode](cMalloc(csize_t(sizeof(BridgeNodeObj))))
  if result != nil:
    zeroMem(result, csize_t(sizeof(BridgeNodeObj)))
    result.kind = kind

proc freeNode(n: BridgeNode) {.inline.} =
  if n != nil:
    if n.data != nil:
      cFree(n.data)
    cFree(n)

proc copyPayload(n: BridgeNode, src: pointer, len: uint) =
  n.len = csize_t(len)
  n.data = nil
  if len > 0 and src != nil:
    n.data = cMalloc(csize_t(len))
    if n.data != nil:
      copyMem(n.data, src, int(len))

proc formatErrorBuf(dst: var array[512, char], code: clong) =
  discard cSnprintf(cast[cstring](dst[0].addr), csize_t(dst.len), "NSError code %ld", code)

proc formatErrorPayload(n: BridgeNode, code: clong) =
  var tmp: array[128, char]
  discard cSnprintf(cast[cstring](tmp[0].addr), csize_t(tmp.len), "NSError code %ld", code)
  var nlen = 0
  while nlen < tmp.len and tmp[nlen] != '\0':
    inc nlen
  if nlen > 0:
    copyPayload(n, addr tmp[0], uint(nlen))

proc enqueueLocked(ctx: ptr BridgeContext, n: BridgeNode) =
  if n == nil:
    return
  if ctx.tail == nil:
    ctx.head = n
    ctx.tail = n
  else:
    ctx.tail.next = n
    ctx.tail = n

proc popNodeLocked(ctx: ptr BridgeContext): BridgeNode =
  result = ctx.head
  if result != nil:
    ctx.head = result.next
    if ctx.head == nil:
      ctx.tail = nil
    result.next = nil

proc signalSem(s: DispatchSemaphore) {.inline.} =
  discard dispatchSemaphoreSignal(s)

proc waitSem(sem: DispatchSemaphore, timeoutMs: int): bool {.inline.} =
  let deadline = if timeoutMs < 0: uint64.high
                 else: dispatchTime(0, int64(timeoutMs) * 1_000_000'i64)
  result = dispatchSemaphoreWait(sem, deadline) == 0

proc handleReceiveDone(ctx: ptr BridgeContext, m, e: pointer) =
  if ctx == nil:
    return
  let pool = newAutoreleasePool()

  let closeCodeVal = if ctx.task != nil: msg0l(ctx.task, "closeCode") else: 0.clong
  let isClose = closeCodeVal != 0
  let isError = (not isClose) and (e != nil or m == nil)

  var node: BridgeNode = nil
  if isClose:
    node = newNode(3)
    if node != nil:
      node.code = cint(closeCodeVal)
      let reasonObj = msg0(ctx.task, "closeReason")
      if reasonObj != nil:
        let rp = msg0(reasonObj, "bytes")
        let rl = msg0u(reasonObj, "length")
        copyPayload(node, rp, rl)
  elif isError:
    node = newNode(4)
    if node != nil:
      formatErrorPayload(node, msg0l(e, "code"))
  else:
    if msg0l(m, "type") == MsgTypeText:
      let nsstr = msg0(m, "string")
      let utf8 = utf8CStr(nsstr)
      let len = if nsstr != nil:
        msg1u(nsstr, "lengthOfBytesUsingEncoding:", NsUtf8Encoding)
      else:
        0.uint
      node = newNode(1)
      if node != nil:
        copyPayload(node, cast[pointer](utf8), len)
    else:
      let dataObj = msg0(m, "data")
      let bytesPtr = if dataObj != nil: msg0(dataObj, "bytes") else: nil
      let len = if dataObj != nil: msg0u(dataObj, "length") else: 0.uint
      node = newNode(2)
      if node != nil:
        copyPayload(node, bytesPtr, len)

  let nodeUsable = node != nil and (node.len == 0 or node.data != nil)
  var
    appended = false
    continuePump = false
    openFailed = false
    signalMsg = false

  acquire(ctx.mtx)
  if isClose:
    if ctx.closeEnqueued == 0 and nodeUsable:
      enqueueLocked(ctx, node)
      appended = true
    ctx.closeEnqueued = 1
    ctx.closed = 1
    signalMsg = appended
  elif isError:
    if ctx.closed == 0:
      if nodeUsable:
        enqueueLocked(ctx, node)
        appended = true
      formatErrorBuf(ctx.terminalErrBuf, msg0l(e, "code"))
      ctx.terminalFailed = 1
      ctx.closed = 1
      signalMsg = appended
      if ctx.openState == 0:
        ctx.openState = 2
        openFailed = true
  else:
    if ctx.closed == 0 and nodeUsable:
      enqueueLocked(ctx, node)
      appended = true
      continuePump = true
      signalMsg = true
    elif ctx.closed == 0:
      ctx.closed = 1
      ctx.terminalFailed = 1
      copyToFixed512(ctx.terminalErrBuf, "WebSocket out of memory")
      signalMsg = true
      if ctx.openState == 0:
        ctx.openState = 2
        openFailed = true
  release(ctx.mtx)

  if not appended:
    freeNode(node)
  if signalMsg:
    signalSem(ctx.msgSem)
  if openFailed:
    signalSem(ctx.openSem)
  drainPool(pool)
  if continuePump:
    void1p(ctx.task, "receiveMessageWithCompletionHandler:", ctx.recvBlock)

proc startPump(ctx: ptr BridgeContext) =
  acquire(ctx.mtx)
  if ctx.closed != 0:
    release(ctx.mtx)
    return
  release(ctx.mtx)
  void1p(ctx.task, "receiveMessageWithCompletionHandler:", ctx.recvBlock)

proc handleSendDone(ctx: ptr BridgeContext, err: pointer) =
  if ctx == nil:
    return
  let pool = newAutoreleasePool()
  acquire(ctx.mtx)
  ctx.sendDone = 1
  if err != nil:
    ctx.sendFailed = 1
    formatErrorBuf(ctx.sendErrBuf, msg0l(err, "code"))
  release(ctx.mtx)
  signalSem(ctx.sendSem)
  drainPool(pool)

var NSConcreteStackBlock {.importc: "_NSConcreteStackBlock".}: pointer

const BlockHasCopyDispose = 1 shl 25

proc receiveBlockInvoke(b: ptr ReceiveBlockObj, m, e: pointer) {.cdecl.} =
  handleReceiveDone(b.box.ctx, m, e)

proc sendBlockInvoke(b: ptr SendBlockObj, err: pointer) {.cdecl.} =
  handleSendDone(b.box.ctx, err)

proc copyReceiveBlock(dst, src: pointer) {.cdecl.} =
  let d = cast[ptr ReceiveBlockObj](dst)
  let s = cast[ptr ReceiveBlockObj](src)
  d.isa = s.isa
  d.flags = s.flags
  d.reserved = s.reserved
  d.invoke = s.invoke
  d.descriptor = s.descriptor
  # _Block_copy already memcpy'd the block; clear raw slot without touching refcounts
  # so typed ref assignment adds exactly one new reference for the heap copy.
  cast[ptr RawBoxBlock](dst).box = nil
  d.box = s.box

proc disposeReceiveBlock(src: pointer) {.cdecl.} =
  let b = cast[ptr ReceiveBlockObj](src)
  b.box = nil

proc copySendBlock(dst, src: pointer) {.cdecl.} =
  let d = cast[ptr SendBlockObj](dst)
  let s = cast[ptr SendBlockObj](src)
  d.isa = s.isa
  d.flags = s.flags
  d.reserved = s.reserved
  d.invoke = s.invoke
  d.descriptor = s.descriptor
  # _Block_copy already memcpy'd the block; clear raw slot without touching refcounts
  # so typed ref assignment adds exactly one new reference for the heap copy.
  cast[ptr RawBoxBlock](dst).box = nil
  d.box = s.box

proc disposeSendBlock(src: pointer) {.cdecl.} =
  let b = cast[ptr SendBlockObj](src)
  b.box = nil

var receiveBlockDesc = BlockDescriptor(
  reserved: 0,
  size: culong(sizeof(ReceiveBlockObj)),
  copyFn: copyReceiveBlock,
  disposeFn: disposeReceiveBlock
)
var sendBlockDesc = BlockDescriptor(
  reserved: 0,
  size: culong(sizeof(SendBlockObj)),
  copyFn: copySendBlock,
  disposeFn: disposeSendBlock
)

proc newReceiveBlock(box: WsBox): pointer =
  var b: ReceiveBlockObj
  b.isa = NSConcreteStackBlock
  b.flags = cint(BlockHasCopyDispose)
  b.invoke = cast[pointer](receiveBlockInvoke)
  b.descriptor = addr receiveBlockDesc
  b.box = box
  result = blockCopyRaw(addr b)

proc newSendBlock(box: WsBox): pointer =
  var b: SendBlockObj
  b.isa = NSConcreteStackBlock
  b.flags = cint(BlockHasCopyDispose)
  b.invoke = cast[pointer](sendBlockInvoke)
  b.descriptor = addr sendBlockDesc
  b.box = box
  result = blockCopyRaw(addr b)

proc cbDidOpen(self: pointer, cmd: ObjcSEL, session: pointer, task: pointer, proto: pointer) {.cdecl.} =
  discard cmd
  discard session
  discard task
  let pool = newAutoreleasePool()
  let ctx = cast[ptr BridgeContext](
    objcGetAssoc(cast[pointer](self), cast[pointer](addr ctxAssocKey))
  )
  if ctx != nil:
    var didOpen = false
    acquire(ctx.mtx)
    if ctx.closed == 0 and ctx.openState == 0:
      ctx.openState = 1
      copyToFixed256(ctx.protocolBuf, utf8CStr(proto))
      didOpen = true
    release(ctx.mtx)
    if didOpen:
      signalSem(ctx.openSem)
  drainPool(pool)

proc cbDidClose(
  self: pointer, cmd: ObjcSEL, session: pointer, task: pointer, closeCode: clong, reason: pointer
) {.cdecl.} =
  discard cmd
  discard session
  discard task
  let pool = newAutoreleasePool()
  let ctx = cast[ptr BridgeContext](
    objcGetAssoc(cast[pointer](self), cast[pointer](addr ctxAssocKey))
  )
  if ctx != nil:
    let node = newNode(3)
    if node != nil:
      node.code = cint(closeCode)
      let nsData = reason
      if nsData != nil:
        let bytesPtr = msg0(nsData, "bytes")
        let len = msg0u(nsData, "length")
        copyPayload(node, bytesPtr, len)

    var appended = false
    var openFailed = false
    acquire(ctx.mtx)
    if ctx.closeEnqueued == 0 and node != nil:
      enqueueLocked(ctx, node)
      appended = true
    ctx.closeEnqueued = 1
    ctx.closed = 1
    if ctx.openState == 0:
      ctx.openState = 2
      openFailed = true
    release(ctx.mtx)

    if not appended:
      freeNode(node)
    else:
      signalSem(ctx.msgSem)
    if openFailed:
      signalSem(ctx.openSem)
    signalSem(ctx.sendSem)
  drainPool(pool)

proc cbDidComplete(
  self: pointer, cmd: ObjcSEL, session: pointer, task: pointer, error: pointer
) {.cdecl.} =
  discard cmd
  discard session
  discard task
  let pool = newAutoreleasePool()
  let ctx = cast[ptr BridgeContext](
    objcGetAssoc(cast[pointer](self), cast[pointer](addr ctxAssocKey))
  )
  if ctx != nil:
    let errPtr = error
    var notify = false
    acquire(ctx.mtx)
    if errPtr != nil and ctx.closed == 0:
      formatErrorBuf(ctx.terminalErrBuf, msg0l(errPtr, "code"))
      formatErrorBuf(ctx.openErrBuf, msg0l(errPtr, "code"))
      ctx.terminalFailed = 1
      ctx.closed = 1
      if ctx.openState == 0:
        ctx.openState = 2
      notify = true
    release(ctx.mtx)
    if notify:
      signalSem(ctx.msgSem)
      signalSem(ctx.sendSem)
      signalSem(ctx.openSem)
  drainPool(pool)

proc makeDelegateClass(): pointer =
  let cls = objcAllocClassPair(
    objcGetClassRaw("NSObject"), "PuppyWebSocketSessionDelegate", 0
  )
  if cls == nil:
    raise newException(PuppyError, "Could not allocate WebSocket delegate class")
  discard classAddMethodRaw(
    cls,
    sel("URLSession:webSocketTask:didOpenWithProtocol:"),
    cast[ObjcImp](cbDidOpen),
    "v@:@@@"
  )
  discard classAddMethodRaw(
    cls,
    sel("URLSession:webSocketTask:didCloseWithCode:reason:"),
    cast[ObjcImp](cbDidClose),
    "v@:@@q@"
  )
  discard classAddMethodRaw(
    cls,
    sel("URLSession:task:didCompleteWithError:"),
    cast[ObjcImp](cbDidComplete),
    "v@:@@@"
  )
  objcRegClassPair(cls)
  result = cls

proc freeCtxMemory(ctx: ptr BridgeContext) {.raises: [].} =
  if ctx == nil:
    return
  var n = ctx.head
  while n != nil:
    let nxt = n.next
    freeNode(n)
    n = nxt
  deinitLock(ctx.mtx)
  dispatchRelease(ctx.openSem.pointer)
  dispatchRelease(ctx.msgSem.pointer)
  dispatchRelease(ctx.sendSem.pointer)
  cFree(ctx)

proc releaseObjCResources(ctx: ptr BridgeContext) =
  acquire(ctx.mtx)
  ctx.closed = 1
  release(ctx.mtx)

  if ctx.delegate != nil:
    objcSetAssoc(
      ctx.delegate, cast[pointer](addr ctxAssocKey), nil, AssocPolicyAssign
    )
  if ctx.session != nil:
    void0(ctx.session, "invalidateAndCancel")
  if ctx.task != nil:
    void0(ctx.task, "cancel")

  if ctx.queue != nil:
    void0(ctx.queue, "waitUntilAllOperationsAreFinished")

  if ctx.task != nil:
    void0(ctx.task, "release")
    ctx.task = nil
  if ctx.session != nil:
    void0(ctx.session, "release")
    ctx.session = nil
  if ctx.delegate != nil:
    void0(ctx.delegate, "release")
    ctx.delegate = nil

  if ctx.queue != nil:
    void0(ctx.queue, "release")
    ctx.queue = nil

  # Drop our own +1 block references; Foundation-held copies keep WsBox alive.
  if ctx.recvBlock != nil:
    void0(ctx.recvBlock, "release")
    ctx.recvBlock = nil
  if ctx.sendBlock != nil:
    void0(ctx.sendBlock, "release")
    ctx.sendBlock = nil

proc teardownWebSocket(
  ws: BackendWebSocket, code: int, reason: string, sendClose: bool
) =
  let box = ws.box
  let ctx = if box != nil: box.ctx else: nil
  if ctx != nil:
    if sendClose and ctx.task != nil:
      acquire(ctx.mtx)
      let wasOpen = ctx.closed == 0
      release(ctx.mtx)
      if wasOpen:
        let pool = newAutoreleasePool()
        let reasonData = makeData(
          if reason.len > 0: cast[pointer](unsafeAddr reason[0]) else: nil,
          reason.len
        )
        voidLp(ctx.task, "cancelWithCloseCode:reason:", code.clong, reasonData)
        drainPool(pool)
    releaseObjCResources(ctx)
    ws.box = nil
  ws.closeCode = code
  ws.closeReason = reason
  ws.readyState = wsClosed

proc backendClose*(ws: BackendWebSocket, code: int, reason: string) =
  teardownWebSocket(ws, code, reason, sendClose = true)

proc backendConnect*(
  url: Url,
  headers: HttpHeaders,
  protocols: seq[string],
  timeoutMs: int,
  maxMessageSize: int
): BackendWebSocket {.raises: [PuppyError].} =
  if objcGetClassRaw("NSURLSessionWebSocketTask") == nil:
    raise newException(
      PuppyError, "NSURLSessionWebSocketTask requires macOS 10.15 or later"
    )
  if delegateClass == nil:
    delegateClass = makeDelegateClass()

  result = BackendWebSocket(
    timeoutMs: timeoutMs,
    maxMessageSize: maxMessageSize,
    readyState: wsConnecting
  )

  let pool = newAutoreleasePool()
  try:
    let ctx = cast[ptr BridgeContext](cMalloc(csize_t(sizeof(BridgeContext))))
    zeroMem(ctx, csize_t(sizeof(BridgeContext)))
    initLock(ctx.mtx)
    ctx.openSem = dispatchSemaphoreCreate(0)
    ctx.msgSem = dispatchSemaphoreCreate(0)
    ctx.sendSem = dispatchSemaphoreCreate(0)
    result.box = WsBox(ctx: ctx)

    let nsUrl = msg1p(
      objcGetClassRaw("NSURL"), "URLWithString:", makeString($url)
    )
    if nsUrl == nil:
      raise newException(PuppyError, "Invalid WebSocket URL")

    let req = msg1p(
      objcGetClassRaw("NSMutableURLRequest"), "requestWithURL:", nsUrl
    )
    void1p(req, "setHTTPMethod:", makeString("GET"))
    void1d(req, "setTimeoutInterval:", timeoutMs.float64 / 1000.0)
    for (k, v) in headers:
      void2p(req, "setValue:forHTTPHeaderField:", makeString(v), makeString(k))
    if protocols.len > 0:
      let protoHeader = protocols.join(", ")
      void2p(
        req,
        "setValue:forHTTPHeaderField:",
        makeString(protoHeader),
        makeString("Sec-WebSocket-Protocol")
      )

    let dlg = msg0(msg0(delegateClass, "alloc"), "init")
    ctx.delegate = dlg
    let queue = msg0(
      msg0(objcGetClassRaw("NSOperationQueue"), "alloc"), "init"
    )
    ctx.queue = queue
    void1l(queue, "setMaxConcurrentOperationCount:", 1.clong)

    let cfg = msg0(
      objcGetClassRaw("NSURLSessionConfiguration"),
      "defaultSessionConfiguration"
    )
    let session = msg0(
      msg3p(
        objcGetClassRaw("NSURLSession"),
        "sessionWithConfiguration:delegate:delegateQueue:",
        cfg,
        dlg,
        queue
      ),
      "retain"
    )
    ctx.session = session
    if session == nil:
      raise newException(PuppyError, "Could not create NSURLSession")

    let task = msg0(
      msg1p(
        session, "webSocketTaskWithRequest:", req
      ),
      "retain"
    )
    ctx.task = task
    if task == nil:
      raise newException(PuppyError, "Could not create NSURLSessionWebSocketTask")

    objcSetAssoc(
      dlg, cast[pointer](addr ctxAssocKey), cast[pointer](ctx), AssocPolicyAssign
    )
    ctx.recvBlock = newReceiveBlock(result.box)
    ctx.sendBlock = newSendBlock(result.box)

    void0(task, "resume")

    let deadline = epochTime() + timeoutMs.float64 / 1000.0
    while true:
      acquire(ctx.mtx)
      let st = ctx.openState
      let closedFrame = ctx.closeEnqueued != 0
      release(ctx.mtx)
      if st == 1 or closedFrame:
        break
      if st == 2:
        acquire(ctx.mtx)
        let msg = fixedToString(ctx.openErrBuf)
        release(ctx.mtx)
        raise newException(
          PuppyError,
          (if msg.len > 0: "WebSocket handshake failed: " & msg
           else: "WebSocket handshake failed")
        )
      let remaining = int((deadline - epochTime()) * 1000.0)
      if remaining <= 0:
        raise newException(PuppyError, "WebSocket connect timed out")
      discard waitSem(ctx.openSem, min(remaining, 1000))

    acquire(ctx.mtx)
    let peerClosedAlready = ctx.closed != 0
    let gotCloseFrame = ctx.closeEnqueued != 0
    result.protocol = fixedToString(ctx.protocolBuf)
    release(ctx.mtx)
    if peerClosedAlready and not gotCloseFrame:
      raise newException(
        PuppyError, "WebSocket connection closed during handshake"
      )

    result.readyState = wsOpen
    startPump(ctx)
  except PuppyError:
    teardownWebSocket(result, 1006, "", sendClose = false)
    raise
  finally:
    drainPool(pool)

proc backendSend*(ws: BackendWebSocket, message: WebSocketMessage) {.raises: [PuppyError].} =
  if ws.box == nil or ws.box.ctx == nil or ws.readyState != wsOpen:
    raise newException(PuppyError, "WebSocket is not open")

  var text = ""
  var bin: seq[byte] = @[]
  case message.kind
  of wsmText:
    if validateUtf8(message.text) != -1:
      raise newException(PuppyError, "Text WebSocket message is not valid UTF-8")
    text = message.text
  of wsmBinary:
    bin = message.data
  of wsmClose:
    raise newException(PuppyError, "Use close() to close a WebSocket")

  let ctx = ws.box.ctx
  let pool = newAutoreleasePool()
  try:
    var msgObj: pointer = nil
    if message.kind == wsmText:
      let allocNs = msg0(objcGetClassRaw("NSString"), "alloc")
      let nsstr = cast[proc(
        o: pointer, cmd: ObjcSEL, b: pointer, n: uint, enc: uint
      ): pointer {.cdecl, raises: [].}](objcMsgSendRaw)(
        allocNs,
        sel("initWithBytes:length:encoding:"),
        if text.len > 0: cast[pointer](unsafeAddr text[0]) else: nil,
        uint(text.len),
        NsUtf8Encoding
      )
      msgObj = msg1p(
        msg0(objcGetClassRaw("NSURLSessionWebSocketMessage"), "alloc"),
        "initWithString:",
        nsstr
      )
      void0(nsstr, "release")
    else:
      let dataObj = makeData(
        if bin.len > 0: cast[pointer](addr bin[0]) else: nil, bin.len
      )
      msgObj = msg1p(
        msg0(objcGetClassRaw("NSURLSessionWebSocketMessage"), "alloc"),
        "initWithData:",
        dataObj
      )
    if msgObj == nil:
      raise newException(PuppyError, "Could not create WebSocket message")

    acquire(ctx.mtx)
    ctx.sendDone = 0
    ctx.sendFailed = 0
    release(ctx.mtx)

    void2p(ctx.task, "sendMessage:completionHandler:", msgObj, ctx.sendBlock)
    void0(msgObj, "release")

    let deadline = epochTime() + ws.timeoutMs.float64 / 1000.0
    var
      failed = false
      errMsg = ""
    while true:
      acquire(ctx.mtx)
      let done = ctx.sendDone == 1
      if done:
        failed = ctx.sendFailed == 1
        errMsg = fixedToString(ctx.sendErrBuf)
      release(ctx.mtx)
      if done:
        break
      let remaining = int((deadline - epochTime()) * 1000.0)
      if remaining <= 0:
        teardownWebSocket(ws, 1006, "", sendClose = false)
        raise newException(
          PuppyError, "WebSocket send timed out (connection closed)"
        )
      discard waitSem(ctx.sendSem, min(remaining, 1000))
    if failed:
      raise newException(
        PuppyError,
        (if errMsg.len > 0: "WebSocket send failed: " & errMsg
         else: "WebSocket send failed")
      )
  finally:
    drainPool(pool)

proc backendReceive*(ws: BackendWebSocket): WebSocketMessage {.raises: [PuppyError].} =
  if ws.box == nil or ws.box.ctx == nil or ws.readyState != wsOpen:
    raise newException(PuppyError, "WebSocket is closed")

  let ctx = ws.box.ctx
  let deadline = epochTime() + ws.timeoutMs.float64 / 1000.0
  while true:
    acquire(ctx.mtx)
    let n = popNodeLocked(ctx)
    let closedNow = ctx.closed != 0
    let termFailed = ctx.terminalFailed == 1
    var termMsg = ""
    if termFailed:
      termMsg = fixedToString(ctx.terminalErrBuf)
    release(ctx.mtx)

    if n != nil:
      case n.kind
      of 1:
        if int(n.len) > ws.maxMessageSize:
          freeNode(n)
          backendClose(ws, 1009, "Message too big")
          raise newException(PuppyError, "WebSocket message exceeds maximum size")
        let s = bytesToString(n.data, n.len)
        freeNode(n)
        if validateUtf8(s) != -1:
          teardownWebSocket(ws, 1007, "Invalid UTF-8", sendClose = true)
          raise newException(
            PuppyError, "Received WebSocket text message is not valid UTF-8"
          )
        return WebSocketMessage(kind: wsmText, text: s)
      of 2:
        if int(n.len) > ws.maxMessageSize:
          freeNode(n)
          backendClose(ws, 1009, "Message too big")
          raise newException(PuppyError, "WebSocket message exceeds maximum size")
        var d = newSeq[byte](int(n.len))
        if n.len > 0 and n.data != nil:
          copyMem(addr d[0], n.data, int(n.len))
        freeNode(n)
        return WebSocketMessage(kind: wsmBinary, data: move(d))
      of 3:
        let code = int(n.code)
        let reason = bytesToString(n.data, n.len)
        freeNode(n)
        teardownWebSocket(ws, code, reason, sendClose = false)
        return WebSocketMessage(
          kind: wsmClose, closeCode: code, closeReason: reason
        )
      else:
        let msg = bytesToString(n.data, n.len)
        freeNode(n)
        teardownWebSocket(ws, 1006, "", sendClose = false)
        raise newException(
          PuppyError,
          (if msg.len > 0: "WebSocket receive failed: " & msg
           else: "WebSocket connection error")
        )

    if closedNow or termFailed:
      teardownWebSocket(ws, 1006, "", sendClose = false)
      raise newException(
        PuppyError,
        (if termMsg.len > 0: "WebSocket closed: " & termMsg
         else: "WebSocket is closed")
      )

    let remaining = int((deadline - epochTime()) * 1000.0)
    if remaining <= 0:
      raise newException(PuppyError, "WebSocket receive timed out")
    discard waitSem(ctx.msgSem, min(remaining, 1000))
