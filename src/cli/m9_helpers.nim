## Aides CLI M9 : décodage ChannelDef.queueWaitMs et sortie canonique inspect --json (C7, C8, AC8.1).
import std/[json, options, strutils]
import ../core/[ids, types, graph]
import ./[control, m8_helpers]

type
  CliNormFn* = proc(raw: JsonNode): tuple[ok: bool, graph: GraphDef, error: string]
  FlexSemParser* = proc(s: string): Option[ChannelSemantics]
  FlexKindParser* = proc(s: string): Option[MessageKind]

proc parseCliChannelDef*(chItem: JsonNode,
                         parseSem: FlexSemParser,
                         parseKind: FlexKindParser):
    tuple[ok: bool, ch: ChannelDef, error: string] =
  ## Décode un ChannelDef CLI incluant queueWaitMs optionnel >= 0 (C7.5).
  var zeroCh = ChannelDef()
  if chItem.kind != JObject or not chItem.hasKey("id") or chItem["id"].kind != JString:
    result = (false, zeroCh, "ChannelDef requires string 'id'")
    return
  let chIdStr = chItem["id"].getStr()
  if not chItem.hasKey("semantics") or chItem["semantics"].kind != JString:
    result = (false, zeroCh, "Channel '" & chIdStr & "' missing semantics")
    return
  let semOpt = parseSem(chItem["semantics"].getStr())
  if semOpt.isNone:
    result = (false, zeroCh, "Unknown ChannelSemantics '" & chItem["semantics"].getStr() & "'")
    return
  var capVal = 0
  if chItem.hasKey("capacity") and chItem["capacity"].kind != JNull:
    if chItem["capacity"].kind != JInt:
      result = (false, zeroCh, "Channel '" & chIdStr & "' capacity must be an integer")
      return
    capVal = chItem["capacity"].getInt()
  var qWaitVal = 0
  if chItem.hasKey("queueWaitMs") and chItem["queueWaitMs"].kind != JNull:
    if chItem["queueWaitMs"].kind != JInt or chItem["queueWaitMs"].getBiggestInt() < 0:
      result = (false, zeroCh, "Channel '" & chIdStr & "' queueWaitMs must be a non-negative integer")
      return
    qWaitVal = chItem["queueWaitMs"].getInt()
  var allowed: seq[MessageKind] = @[]
  if chItem.hasKey("allowedKinds") and chItem["allowedKinds"].kind != JNull:
    if chItem["allowedKinds"].kind != JArray:
      result = (false, zeroCh, "Channel '" & chIdStr & "' allowedKinds must be an array")
      return
    for ak in chItem["allowedKinds"].items:
      if ak.kind != JString:
        result = (false, zeroCh, "Channel allowedKinds items must be strings")
        return
      let mkOpt = parseKind(ak.getStr())
      if mkOpt.isNone:
        result = (false, zeroCh, "Unknown MessageKind '" & ak.getStr() & "'")
        return
      allowed.add(mkOpt.get())
  let cMeta = if chItem.hasKey("meta"): canonicalJson(chItem["meta"]) else: newJNull()
  result = (true, ChannelDef(
    id: ChannelId(chIdStr),
    semantics: semOpt.get(),
    capacity: capVal,
    queueWaitMs: qWaitVal,
    allowedKinds: allowed,
    meta: cMeta
  ), "")

proc applyM9EventAliasFlag*(cmd: ParsedCommand, opts: var M8RunOptions): string =
  ## Applique les alias CLI M9 (--events, --fault-inject, --clock-advance-ms) sur M8RunOptions en rejetant tout conflit (C6-C8).
  let evAlias = getFlagStr(cmd, "--events").strip()
  if evAlias.len > 0:
    if opts.eventsPath.len > 0 and opts.eventsPath != evAlias:
      result = "Conflicting --events and --event-sink/--events-out paths"
      return
    opts.eventsPath = evAlias
  let fltAlias = getFlagStr(cmd, "--fault-inject").strip()
  if fltAlias.len > 0:
    if opts.injectFault.len > 0 and opts.injectFault != fltAlias:
      result = "Conflicting --fault-inject and --inject-fault values"
      return
    opts.injectFault = fltAlias
  if hasFlag(cmd, "--clock-advance-ms"):
    let clkAlias = int64(getFlagInt(cmd, "--clock-advance-ms", 0))
    if opts.clockOffsetMs != 0'i64 and opts.clockOffsetMs != clkAlias:
      result = "Conflicting --clock-offset-ms and --clock-advance-ms values"
      return
    if opts.clockOffsetMs == 0'i64:
      opts.clockOffsetMs = clkAlias
  result = ""

proc isMergeOwnedSlot*(g: GraphDef, nodeIdStr, slotName: string): bool =
  ## Indique si slotName est détenu comme sortie d'un autre nœud ncMerge dans g (C7, T2-P2-C7-03).
  if slotName.len == 0:
    result = false
    return
  for n in g.nodes:
    if n.category == ncMerge and $n.id != nodeIdStr:
      if SlotId(slotName) in n.writes:
        result = true
        return
      if not n.config.isNil and n.config.kind == JObject and
         n.config.hasKey("outputSlot") and n.config["outputSlot"].kind == JString and
         n.config["outputSlot"].getStr().strip() == slotName:
        result = true
        return
  result = false

proc inspectGraphJsonPayload*(artKind, sv, summary: string, doc: JsonNode,
                              normFn: CliNormFn): JsonNode =
  ## Construit le JSON canonique de `orch inspect --json` avec 'graph' normalisé pour GraphDef (AC8.1, C7, C8).
  var payload = %*{
    "artifact": artKind,
    "schemaVersion": sv,
    "summary": summary
  }
  if artKind == "GraphDef" and not normFn.isNil:
    let normRes = normFn(doc)
    if normRes.ok:
      payload["graph"] = graphToJson(normRes.graph)
  result = canonicalJson(payload)
