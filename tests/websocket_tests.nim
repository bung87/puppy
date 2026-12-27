import puppy, std/[os, osproc, streams, strutils]

let pythonExe = if findExe("python3").len > 0: "python3" else: "python"
let server = startProcess(
  pythonExe,
  args = ["tests/ws_server.py"],
  options = {poUsePath}
)

var port = 0
try:
  let readyLine = server.outputStream.readLine().strip()
  let parts = readyLine.split(" ")
  doAssert parts.len == 2 and parts[0] == "READY", readyLine
  port = parseInt(parts[1])
  let baseUrl = "ws://127.0.0.1:" & $port

  block textAndBinary:
    let ws = connect(
      baseUrl & "/",
      headers = @[Header(key: "X-Test", value: "1")],
      protocols = @["puppy-proto"]
    )
    doAssert ws.readyState == wsOpen
    doAssert ws.protocol == "puppy-proto"

    ws.send("hello")
    let textMsg = ws.receive()
    doAssert textMsg.kind == wsmText and textMsg.text == "hello"

    var binData = newSeq[byte](100_000)
    for i in 0 ..< binData.len:
      binData[i] = byte(i mod 251)
    ws.send(binData)
    let binMsg = ws.receive()
    doAssert binMsg.kind == wsmBinary and binMsg.data == binData

    ws.send("")
    let emptyMsg = ws.receive()
    doAssert emptyMsg.kind == wsmText and emptyMsg.text == ""

    ws.close(1000, "done")
    doAssert ws.readyState == wsClosed
    ws.close()

  block fragmentedAndInterleavedPing:
    let ws = connect(baseUrl & "/fragment")
    ws.send("go")
    let msg = ws.receive()
    doAssert msg.kind == wsmText and msg.text == "hello-world"
    ws.close()

    let ws2 = connect(baseUrl & "/interleave")
    ws2.send("go")
    let msg2 = ws2.receive()
    doAssert msg2.kind == wsmText and msg2.text == "firstsecond"
    ws2.close()

  block peerClose:
    let ws = connect(baseUrl & "/close")
    let msg = ws.receive()
    doAssert msg.kind == wsmClose
    doAssert msg.closeCode == 1000 and msg.closeReason == "server bye", $msg
    doAssert ws.readyState == wsClosed
    ws.close()

  block subprotocolSelection:
    let ws = connect(baseUrl & "/", protocols = @["other", "puppy-proto"])
    doAssert ws.protocol == "puppy-proto"
    ws.close()

  block handshakeRejected:
    doAssertRaises(PuppyError):
      discard connect(baseUrl & "/reject")

  block receiveTimeout:
    let ws = connect(baseUrl & "/silent", timeout = 0.3)
    doAssertRaises(PuppyError):
      discard ws.receive()
    ws.close()

  block receiveTimeoutKeepsConnectionOpen:
    let ws = connect(baseUrl & "/", timeout = 0.3)
    doAssertRaises(PuppyError):
      discard ws.receive()
    ws.send("still-open")
    let msg = ws.receive()
    doAssert msg.kind == wsmText and msg.text == "still-open"
    ws.close()

  block maxMessageSize:
    let ws = connect(baseUrl & "/", maxMessageSize = 64)
    ws.send(repeat('x', 128))
    doAssertRaises(PuppyError):
      discard ws.receive()
    ws.close()

  block invalidUtf8:
    let ws = connect(baseUrl & "/badutf8")
    doAssertRaises(PuppyError):
      discard ws.receive()
    ws.close()

  block invalidArguments:
    doAssertRaises(PuppyError):
      discard connect("http://127.0.0.1:" & $port & "/")
    doAssertRaises(PuppyError):
      discard connect(baseUrl & "/#frag")

  echo "WebSocket tests passed."
finally:
  server.terminate()
  server.close()
