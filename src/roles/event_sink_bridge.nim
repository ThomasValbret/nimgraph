## Pont EventSink NDJSON entre le noyau autonome et la persistance Store (C6, R2, R37, SI-14).
import std/[options, strutils, algorithm]
import ../core/[types, events]
import ../store/event_sink

proc redactEventLine*(line: string, secrets: openArray[string]): string =
  ## Caviarde les secrets connus dans une ligne NDJSON en passe gauche-droite (R37).
  if line.len == 0 or secrets.len == 0:
    result = line
    return
  var ordered: seq[string] = @[]
  for sec in secrets:
    if sec.len > 0 and not (sec in ordered):
      ordered.add(sec)
  if ordered.len == 0:
    result = line
    return
  sort(ordered, proc(a, b: string): int =
    let c = cmp(b.len, a.len)
    result = if c != 0: c else: cmp(a, b)
  )
  var outStr = newStringOfCap(line.len)
  var i = 0
  while i < line.len:
    var matchedLen = 0
    for sec in ordered:
      if sec.len <= line.len - i and line.continuesWith(sec, i):
        matchedLen = sec.len
        break
    if matchedLen > 0:
      outStr.add("[REDACTED]")
      i = i + matchedLen
    else:
      outStr.add(line[i])
      i = i + 1
  result = outStr

proc newFileEventSink*(path: string,
                       secrets: seq[string] = @[],
                       innerEmit: proc(ev: InfoEvent) {.gcsafe.} = nil,
                       redactFn: proc(s: string): string {.gcsafe.} = nil,
                       maxCapacity: int = 0,
                       maxWaitMs: int64 = 0,
                       clock: Clock = Clock(),
                       simulateSaturation: bool = false):
    tuple[ok: bool, sink: EventSink, closeFn: proc() {.gcsafe.}, err: string] =
  ## Construit un EventSink NDJSON persistant avec caviardage, InfoEvent et simulation de saturation (C6, AC6.3).
  let noopClose = proc() {.gcsafe.} = discard
  let openRes = openNdjsonWriter(path, append = false)
  if not openRes.ok:
    result = (false, EventSink(), noopClose, openRes.errMsg)
    return

  let writer = openRes.writer
  let closeFn = proc() {.gcsafe.} =
    close(writer)

  let onEmit = proc(line: string): Option[RuntimeError] {.gcsafe.} =
    var safeLine = redactEventLine(line, secrets)
    if not redactFn.isNil:
      safeLine = redactFn(safeLine)
    let wRes = writeLine(writer, safeLine)
    if not wRes.ok:
      result = some(makeError(ekChannel, wRes.errCode, wRes.errMsg))
      return
    result = none(RuntimeError)

  if simulateSaturation:
    let satSink = newBoundedEventSink(0, maxWaitMs, clock, onEmit, innerEmit)
    result = (true, satSink, closeFn, "")
  elif maxCapacity > 0:
    let bounded = newBoundedEventSink(maxCapacity, maxWaitMs, clock, onEmit, innerEmit)
    result = (true, bounded, closeFn, "")
  else:
    let directSink = EventSink(
      emit: proc(ev: InfoEvent) {.gcsafe.} =
        if not innerEmit.isNil:
          innerEmit(ev),
      emitStream: proc(ev: StreamEvent): Option[RuntimeError] {.gcsafe.} =
        result = onEmit(toNdjsonLine(ev))
    )
    result = (true, directSink, closeFn, "")

proc inspectNdjsonFile*(path: string):
    tuple[ok: bool, timeline: RunTimeline, events: seq[StreamEvent], error: Option[RuntimeError]] =
  ## Lit, valide en mode fermé (1.1) et reconstruit la timeline complète d'un fichier NDJSON (AC6.1, AC6.2).
  let readRes = readNdjsonFile(path)
  if not readRes.ok:
    result = (false, RunTimeline(), @[], some(makeError(ekValidation, "errEventSinkReadFailed", readRes.errMsg)))
    return
  let parseRes = parseNdjsonStream(readRes.content)
  if not parseRes.ok:
    result = (false, RunTimeline(), @[], parseRes.error)
    return
  let tlRes = reconstructTimeline(parseRes.events)
  if not tlRes.ok:
    result = (false, RunTimeline(), @[], tlRes.error)
    return
  result = (true, tlRes.timeline, parseRes.events, none(RuntimeError))
