## ABF2 '##' reassembler. Port of recon/spp_codec.py (self-tested).
import std/tables

const
  Hdr = 0x23'u8   ## '#'
  Star = 0x2a'u8  ## '*'

type
  SppCodec* = object
    parts: Table[int, seq[byte]]
    total: int    ## 0 means "no fragment set in progress"

proc toBytes*(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, ch in s: result[i] = byte(ch)

proc asStr*(b: seq[byte]): string =
  result = newString(b.len)
  for i, x in b: result[i] = char(x)

proc initSppCodec*(): SppCodec =
  SppCodec(parts: initTable[int, seq[byte]](), total: 0)

proc reset*(c: var SppCodec) =
  c.parts = initTable[int, seq[byte]]()
  c.total = 0

proc isFragment(pkt: seq[byte]): bool =
  pkt.len >= 4 and pkt[0] == Hdr and pkt[1] == Hdr

proc splitTerminated(buf: seq[byte]; outp: var seq[seq[byte]]) =
  var start = 0
  for i in 0 .. buf.len:
    if i == buf.len or buf[i] == Star:
      if i > start:
        var msg = buf[start ..< i]
        msg.add(Star)
        outp.add(msg)
      start = i + 1

proc feed*(c: var SppCodec; bytes: seq[byte]): seq[seq[byte]] =
  result = @[]
  if not isFragment(bytes):
    splitTerminated(bytes, result)
    return
  let total = int(bytes[2])
  let idx = int(bytes[3])
  let payload = if bytes.len > 4: bytes[4 .. ^1] else: newSeq[byte](0)
  if c.total == 0: c.total = total
  c.parts[idx] = payload
  if c.parts.len == c.total:
    var complete = true
    for i in 1 .. c.total:
      if not c.parts.hasKey(i): complete = false; break
    if complete:
      var joined: seq[byte] = @[]
      for i in 1 .. c.total: joined.add(c.parts[i])
      c.reset()
      splitTerminated(joined, result)
