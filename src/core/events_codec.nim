## Encodage, décodage strict NDJSON et validation de schéma des StreamEvent (C6, AC6.2, R12).
import std/[json, options, strutils]
import ./[ids, types]

proc normEventPayload*(p: JsonNode): JsonNode =
  ## Normalise une charge JSON d'événement en objet canonique (R12).
  result = if p.isNil or p.kind == JNull: newJObject() else: canonicalJson(p)

proc eventValidationErr*(c, m: string, n = NodeId(""), s = 0): Option[RuntimeError] =
  ## Construit une erreur typée ekValidation pour le flux d'événements (D6).
  result = some(makeError(ekValidation, c, m, n, s))

proc parseStreamEventKind*(s: string): Option[StreamEventKind] =
  ## Parse strict d'un StreamEventKind fermé (C6).
  for k in StreamEventKind:
    if $k == s:
      result = some(k)
      return
  result = none(StreamEventKind)

proc makeStreamEvent*(kind: StreamEventKind, runId: RunId, seq, timestampMs: int64,
                      step: int = 0, nodeId: NodeId = NodeId(""), status: string = "",
                      payload: JsonNode = nil): StreamEvent =
  ## Construit un StreamEvent versionné 1.1 (C6).
  result = StreamEvent(
    schemaVersion: CurrentSchemaVersion,
    seq: seq,
    timestampMs: timestampMs,
    runId: runId,
    step: step,
    kind: kind,
    nodeId: nodeId,
    status: status,
    payload: normEventPayload(payload)
  )

proc streamEventToJson*(ev: StreamEvent): JsonNode =
  ## Sérialise un StreamEvent en JSON canonique 1.1 (R12).
  let p = normEventPayload(ev.payload)
  var o = %*{
    "eventType": $ev.kind,
    "runId": $ev.runId,
    "schemaVersion": CurrentSchemaVersion,
    "seq": ev.seq,
    "step": ev.step,
    "timestampMs": ev.timestampMs
  }
  if not ev.nodeId.isEmpty():
    o["nodeId"] = ev.nodeId.toJson()
  if ev.status.len > 0:
    o["status"] = %ev.status
  if p.kind != JObject or p.len > 0:
    o["payload"] = p
  if ev.kind in sekAccountingReserve..sekAccountingReleaseBeforeSend and p.kind == JObject and p.len > 0:
    let ac = p{"accounting"}
    o["accounting"] = if not ac.isNil and ac.kind == JObject: ac else: p
  result = canonicalJson(o)

proc toNdjsonLine*(ev: StreamEvent): string =
  ## Sérialise un StreamEvent en ligne NDJSON canonique (C6).
  result = toCanonicalJsonString(streamEventToJson(ev), prettyMode = false)

proc streamEventFromJson*(node: JsonNode): tuple[ok: bool, event: StreamEvent, error: Option[RuntimeError]] =
  ## Décode un StreamEvent en mode fermé sur 1.1 (AC6.2).
  var z = StreamEvent()
  template fail(c, m: string) =
    result = (false, z, eventValidationErr(c, m))
    return
  if node.isNil or node.kind != JObject:
    fail("errMalformedNdjson", "Not obj")
  let vi = checkStrictSchemaVersion(node, CurrentSchemaVersion)
  if vi.isSome:
    result = (false, z, some(makeError(ekVersion, vi.get().code, vi.get().message)))
    return
  let et = node{"eventType"}
  if et.isNil or et.kind != JString:
    fail("errMalformedNdjson", "No eventType")
  let ko = parseStreamEventKind(et.getStr())
  if ko.isNone:
    fail("errUnknownStreamEventType", "Bad eventType")
  let rn = node{"runId"}
  if rn.isNil or rn.kind != JString or rn.getStr().strip().len == 0:
    fail("errInvalidStreamEvent", "Empty runId")
  for k in ["seq", "step", "timestampMs"]:
    let f = node{k}
    if f.isNil or f.kind != JInt or f.getBiggestInt() < 0:
      fail("errInvalidStreamEvent", "Bad " & k)
  let sv = node["step"].getInt()
  var nidS = ""
  var stV = ""
  for k in ["nodeId", "status"]:
    let f = node{k}
    if not f.isNil and f.kind != JNull:
      if f.kind != JString:
        fail("errInvalidStreamEvent", "Bad " & k)
      if k == "nodeId":
        nidS = f.getStr()
      else:
        stV = f.getStr()
  var pVal: JsonNode
  let pn = node{"payload"}
  if not pn.isNil:
    if pn.kind notin {JObject, JNull}:
      fail("errMalformedNdjson", "Bad payload")
    pVal = normEventPayload(pn)
  else:
    var ex = newJObject()
    for k, v in node.pairs:
      if k notin ["schemaVersion", "eventType", "seq", "timestampMs", "runId", "step", "nodeId", "status", "payload"]:
        ex[k] = v
    pVal = canonicalJson(ex)
  result = (
    true,
    StreamEvent(
      schemaVersion: node["schemaVersion"].getStr(),
      seq: node["seq"].getBiggestInt(),
      timestampMs: node["timestampMs"].getBiggestInt(),
      runId: RunId(rn.getStr()),
      step: sv,
      kind: ko.get(),
      nodeId: NodeId(nidS),
      status: stV,
      payload: pVal
    ),
    none(RuntimeError)
  )

proc parseNdjsonLine*(line: string): tuple[ok: bool, event: StreamEvent, error: Option[RuntimeError]] =
  ## Parse et valide une ligne NDJSON en mode fermé (C6.2).
  let t = line.strip()
  if t.len == 0:
    result = (false, StreamEvent(), eventValidationErr("errMalformedNdjson", "Blank"))
    return
  var p: JsonNode = nil
  try:
    p = parseJson(t)
  except JsonParsingError as e:
    result = (false, StreamEvent(), eventValidationErr("errMalformedNdjson", e.msg))
    return
  result = streamEventFromJson(p)

proc parseNdjsonStream*(content: string): tuple[ok: bool, events: seq[StreamEvent], error: Option[RuntimeError]] =
  ## Parse et valide un flux NDJSON avec seq monotone (AC6.2).
  if content.strip().len == 0:
    result = (false, @[], eventValidationErr("errMalformedNdjson", "Empty"))
    return
  var lines = content.splitLines()
  if lines.len > 0 and lines[^1].len == 0:
    lines.setLen(lines.len - 1)
  var evs: seq[StreamEvent] = @[]
  var prev = -1'i64
  for i, ln in lines:
    let r = parseNdjsonLine(ln)
    if not r.ok:
      var e = r.error.get()
      e.message = "L" & $(i + 1) & ": " & e.message
      result = (false, @[], some(e))
      return
    if r.event.seq <= prev:
      result = (false, @[], eventValidationErr("errNonMonotonicSeq", "Bad seq", r.event.nodeId, r.event.step))
      return
    prev = r.event.seq
    evs.add(r.event)
  result = (true, evs, none(RuntimeError))
