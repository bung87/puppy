const
  DefaultMaxWebSocketMessageSize* = 16 * 1024 * 1024

type
  WebSocketState* = enum
    ## Lifecycle state of a WebSocket connection.
    wsConnecting
    wsOpen
    wsClosing
    wsClosed

  WebSocketMessageKind* = enum
    wsmText
    wsmBinary
    wsmClose

  WebSocketMessage* = object
    ## A complete WebSocket message. Close messages carry the peer's close
    ## code and UTF-8 reason.
    case kind*: WebSocketMessageKind
    of wsmText:
      text*: string
    of wsmBinary:
      data*: seq[byte]
    of wsmClose:
      closeCode*: int
      closeReason*: string

proc textMessage*(text: sink string): WebSocketMessage =
  WebSocketMessage(kind: wsmText, text: text)

proc binaryMessage*(data: sink seq[byte]): WebSocketMessage =
  WebSocketMessage(kind: wsmBinary, data: data)
