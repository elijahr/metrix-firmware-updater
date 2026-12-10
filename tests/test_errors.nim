import std/unittest
import "../src/metrix/errors"

suite "errors":
  test "subtype is catchable as UpdaterError":
    proc raiseSize() = raise newException(SizeMismatch, "x")
    try: raiseSize()
    except UpdaterError as e: check e.msg == "x"
  test "each subtype is distinct and raisable":
    expect TimeoutError:    raise newException(TimeoutError, "t")
    expect UnexpectedReply: raise newException(UnexpectedReply, "u")
    expect FlashError:      raise newException(FlashError, "f")
    expect PayloadError:    raise newException(PayloadError, "p")
    expect TransportError:  raise newException(TransportError, "r")
