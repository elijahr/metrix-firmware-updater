import std/unittest
import "../src/metrix/spp"

proc b(s: string): seq[byte] = toBytes(s)

proc fragment(body: string; mtu = 23): seq[seq[byte]] =
  let chunk = mtu - 7
  let data = toBytes(body)
  result = @[]
  let total = (data.len + chunk - 1) div chunk
  var i = 0
  while i < data.len:
    let e = min(i + chunk, data.len)
    var pkt = @[0x23'u8, 0x23'u8, byte(total), byte((i div chunk) + 1)]
    pkt.add(data[i ..< e])
    result.add(pkt)
    i = e

suite "spp `##` reassembly (nim port parity)":
  test "multi-fragment reassembly yields both *-terminated messages":
    var c = initSppCodec()
    var got: seq[seq[byte]] = @[]
    for p in fragment("{\"v\":\"2.2.0\"}*Received firmware file size 196608 bytes.*"):
      got.add(c.feed(p))
    check got.len == 2
    check asStr(got[0]) == "{\"v\":\"2.2.0\"}*"
    check asStr(got[1]) == "Received firmware file size 196608 bytes.*"
  test "single (non-##) notification is a whole message":
    var c = initSppCodec()
    let got = c.feed(b("ACK04*"))
    check got.len == 1 and asStr(got[0]) == "ACK04*"
  test "fragments out of order still reassemble":
    let frags = fragment("abcdefghijklmnopqrstuvwxyz*", 23)  # 2 frags of 16
    check frags.len == 2
    var c = initSppCodec()
    check c.feed(frags[1]).len == 0          # index 2 first
    let got = c.feed(frags[0])
    check got.len == 1 and asStr(got[0]) == "abcdefghijklmnopqrstuvwxyz*"
  test "trailing unterminated piece gets a * appended (matches recon port)":
    var c = initSppCodec()
    let got = c.feed(b("a*b"))
    check got.len == 2 and asStr(got[0]) == "a*" and asStr(got[1]) == "b*"
