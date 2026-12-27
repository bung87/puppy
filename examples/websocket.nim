import puppy

let ws = connect("ws://127.0.0.1:8080/socket", protocols = @["chat"])
try:
  ws.send("hello from puppy")
  let msg = ws.receive()
  case msg.kind
  of wsmText:
    echo "text: ", msg.text
  of wsmBinary:
    echo "binary bytes: ", msg.data.len
  of wsmClose:
    echo "closed: ", msg.closeCode, " ", msg.closeReason
finally:
  ws.close(1000, "done")
