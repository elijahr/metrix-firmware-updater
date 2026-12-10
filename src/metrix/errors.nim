## Exception hierarchy (design §2.5). No failure is swallowed; the UI shows a
## distinct message per type and halts the run.
type
  UpdaterError*    = object of CatchableError
  TimeoutError*    = object of UpdaterError
  UnexpectedReply* = object of UpdaterError
  SizeMismatch*    = object of UpdaterError
  FlashError*      = object of UpdaterError
  PayloadError*    = object of UpdaterError
  TransportError*  = object of UpdaterError
