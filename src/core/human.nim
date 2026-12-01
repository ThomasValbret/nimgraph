## Porte humaine du noyau : attente, validation, confirmation hôte et échéance déclarative (C9.2-C9.4, SI-35, AC35.1-AC35.5).
import std/[json, options, strutils]
import ./[ids, types, graph, payload, state]

const
  HumanWaitingCode* = "errHumanInputWaiting"
  HumanContractCode* = "errHumanInputContract"
  HumanDeniedCode* = "errHostConfirmationDenied"
  HumanTimeoutCode* = "errHumanDeadlineTimeout"
  HumanStaleCode* = "errHumanInputStale"
  HumanDeadlineConfigCode* = "errHumanDeadlineConfig"

type
  HumanGateState* = enum
    hgsReady = "ready"
    hgsWaiting = "waiting"
    hgsRefused = "refused"
    hgsDenied = "denied"
    hgsStale = "stale"

  HumanGateDecision* = object
    state*: HumanGateState
    payload*: JsonNode
    confirmed*: bool
    error*: Option[RuntimeError]
    waitStartedMs*: Option[int64]
    timedOut*: bool
    reason*: string

proc humanOutputSlot*(n: NodeDef): string =
  ## Retourne le slot de sortie déclaré d'un nœud humain (config.outputSlot, sinon premier slot écrit).
  if not n.config.isNil and n.config.kind == JObject and n.config.hasKey("outputSlot") and
     n.config["outputSlot"].kind == JString and n.config["outputSlot"].getStr().len > 0:
    result = n.config["outputSlot"].getStr()
  elif n.writes.len > 0:
    result = $n.writes[0]
  else:
    result = ""

proc humanDeadlineMs*(n: NodeDef): Option[int64] =
  ## Lit `deadlineMs` optionnel de NodeDef.config (SI-35) ; absent = pas d'échéance.
  if n.config.isNil or n.config.kind != JObject or not n.config.hasKey("deadlineMs"):
    return none(int64)
  let d = n.config["deadlineMs"]
  if d.kind != JInt:
    return none(int64)
  let v = d.getBiggestInt()
  if v <= 0:
    return none(int64)
  result = some(v)

proc humanOnTimeout*(n: NodeDef): string =
  ## Lit `onTimeout` (`default`|`fail`) ; défaut de lecture = `fail` si échéance sans variante explicite.
  if n.config.isNil or n.config.kind != JObject or not n.config.hasKey("onTimeout"):
    return ""
  if n.config["onTimeout"].kind != JString:
    return ""
  result = n.config["onTimeout"].getStr().strip()

proc humanDefaultPayload*(n: NodeDef): Option[JsonNode] =
  ## Lit `defaultPayload` optionnel de NodeDef.config (SI-35).
  if n.config.isNil or n.config.kind != JObject or not n.config.hasKey("defaultPayload"):
    return none(JsonNode)
  result = some(n.config["defaultPayload"])

proc validateHumanPayloadAgainstContracts*(g: GraphDef, node: NodeDef,
    payload: JsonNode): Option[RuntimeError] =
  ## Valide une charge (entrée ou defaultPayload) contre les contrats sortants et le contrat de nœud (C9.3, SI-35).
  let pl = canonicalJson(payload)
  for e in g.outgoingEdges(node.id):
    if e.kind == mkError or e.isErrorEdge or e.payloadContract.isNone:
      continue
    let v = validatePayload(e.payloadContract.get(), pl)
    if v.isSome:
      let ve = v.get()
      return some(makeError(
        ekContract, HumanContractCode,
        "Human payload refused by outgoing edge contract '" & $e.id & "': " & ve.message,
        node.id, meta = canonicalJson(%*{"edgeId": $e.id, "contractCode": ve.code})))
  if node.payloadContract.isSome:
    let v = validatePayload(node.payloadContract.get(), pl)
    if v.isSome:
      return some(makeError(
        ekContract, HumanContractCode,
        "Human payload refused by node contract: " & v.get().message, node.id))
  result = none(RuntimeError)

proc validateHumanDeadlineConfig*(g: GraphDef, node: NodeDef): seq[ValidationIssue] =
  ## Valide deadlineMs/onTimeout/defaultPayload à la construction (SI-35, AC35.2) ; aucun bump de schéma.
  var issues: seq[ValidationIssue] = @[]
  if node.category != ncHuman:
    return issues
  if node.config.isNil or node.config.kind != JObject:
    return issues
  let hasDeadline = node.config.hasKey("deadlineMs")
  let hasOnTimeout = node.config.hasKey("onTimeout")
  let hasDefault = node.config.hasKey("defaultPayload")
  if not hasDeadline and not hasOnTimeout and not hasDefault:
    return issues
  if not hasDeadline:
    issues.add(makeIssue("SI-35", HumanDeadlineConfigCode,
      "ncHuman node '" & $node.id & "' declares timeout config without deadlineMs > 0", node.id))
    return issues
  let dNode = node.config["deadlineMs"]
  if dNode.kind != JInt or dNode.getBiggestInt() <= 0:
    issues.add(makeIssue("SI-35", HumanDeadlineConfigCode,
      "ncHuman node '" & $node.id & "' deadlineMs must be a positive integer", node.id))
  let ot = humanOnTimeout(node)
  if ot.len == 0 or not (ot in ["default", "fail"]):
    issues.add(makeIssue("SI-35", HumanDeadlineConfigCode,
      "ncHuman node '" & $node.id & "' onTimeout must be 'default' or 'fail'", node.id))
  if ot == "default":
    if not hasDefault:
      issues.add(makeIssue("SI-35", HumanDeadlineConfigCode,
        "ncHuman node '" & $node.id & "' onTimeout=default requires defaultPayload", node.id))
    else:
      let verr = validateHumanPayloadAgainstContracts(g, node, node.config["defaultPayload"])
      if verr.isSome:
        issues.add(makeIssue("SI-35", HumanDeadlineConfigCode,
          "ncHuman node '" & $node.id & "' defaultPayload fails payloadContract at graph build: " &
          verr.get().message, node.id))
  elif ot == "fail" and hasDefault:
    issues.add(makeIssue("SI-35", HumanDeadlineConfigCode,
      "ncHuman node '" & $node.id & "' onTimeout=fail must not declare defaultPayload", node.id))
  result = issues

proc evaluateHumanGate*(g: GraphDef, node: NodeDef, runId: RunId, step: int,
                        port: Option[HumanInputPort],
                        clock: Clock = Clock(),
                        waitStartedMs: Option[int64] = none(int64),
                        alreadyResolved: bool = false): HumanGateDecision =
  ## Décide l'état d'un nœud ncHuman : attente, échéance, refus, stale ou entrée prête (C9.2-C9.4, SI-35).
  if alreadyResolved:
    if port.isSome and not port.get().poll.isNil:
      let polled = port.get().poll(runId, node.id)
      if polled.error.isNone and polled.found and not polled.payload.isNil:
        return HumanGateDecision(
          state: hgsStale, payload: canonicalJson(polled.payload), timedOut: false,
          reason: "stale",
          error: some(makeError(ekStale, HumanStaleCode,
            "Late human input after resolution on node '" & $node.id & "' (SI-35)",
            node.id, step)))
    return HumanGateDecision(state: hgsStale, payload: newJNull(), reason: "stale",
      error: some(makeError(ekStale, HumanStaleCode,
        "Human gate already resolved for node '" & $node.id & "' (SI-35)", node.id, step)))

  var started = waitStartedMs
  var polledFound = false
  var polledPayload: JsonNode = nil
  if port.isSome and not port.get().poll.isNil:
    let polled = port.get().poll(runId, node.id)
    if polled.error.isSome:
      return HumanGateDecision(state: hgsRefused, payload: newJNull(), error: polled.error)
    if polled.found and not polled.payload.isNil:
      polledFound = true
      polledPayload = polled.payload

  if polledFound:
    let pl = canonicalJson(polledPayload)
    let verr = validateHumanPayloadAgainstContracts(g, node, pl)
    if verr.isSome:
      var err = verr.get()
      err.step = step
      return HumanGateDecision(state: hgsRefused, payload: pl, error: some(err))
    var confirmed = false
    if not port.get().confirm.isNil:
      let c = port.get().confirm(runId, node.id, pl)
      if not c.approved:
        return HumanGateDecision(state: hgsDenied, payload: pl, error: some(makeError(
          ekContract, HumanDeniedCode,
          "Host confirmation denied for human node '" & $node.id & "': " & c.reason,
          node.id, step)))
      confirmed = true
    return HumanGateDecision(state: hgsReady, payload: pl, confirmed: confirmed,
      error: none(RuntimeError), reason: "human_input", timedOut: false)

  # Pas d'entrée : démarrer ou poursuivre l'attente / échéance (SI-35)
  if not clock.nowMs.isNil and humanDeadlineMs(node).isSome:
    let nowVal = clock.nowMs()
    if started.isNone:
      started = some(nowVal)
    let dl = humanDeadlineMs(node).get()
    if nowVal - started.get() >= dl:
      let ot = humanOnTimeout(node)
      if ot == "default":
        let dp = humanDefaultPayload(node)
        let pl = if dp.isSome: canonicalJson(dp.get()) else: newJNull()
        return HumanGateDecision(
          state: hgsReady, payload: pl, confirmed: false, timedOut: true,
          waitStartedMs: started, reason: "human_timeout", error: none(RuntimeError))
      # fail
      return HumanGateDecision(
        state: hgsRefused, payload: newJNull(), timedOut: true, waitStartedMs: started,
        reason: "human_timeout",
        error: some(makeError(ekTimeout, HumanTimeoutCode,
          "Human gate deadline exceeded on node '" & $node.id & "' (SI-35)",
          node.id, step, meta = canonicalJson(%*{
            "deadlineMs": dl, "waitStartedMs": started.get(), "nowMs": nowVal
          }))))
    return HumanGateDecision(state: hgsWaiting, payload: newJNull(),
      waitStartedMs: started, reason: "waiting", error: none(RuntimeError))

  if port.isNone or port.get().poll.isNil:
    return HumanGateDecision(state: hgsWaiting, payload: newJNull(),
      waitStartedMs: started, reason: "waiting", error: none(RuntimeError))
  result = HumanGateDecision(state: hgsWaiting, payload: newJNull(),
    waitStartedMs: started, reason: "waiting", error: none(RuntimeError))

proc buildHumanOutcome*(g: GraphDef, node: NodeDef, step: int, payload: JsonNode,
                        reason: string = "human_input",
                        timedOut: bool = false): NodeOutcome =
  ## Construit le NodeOutcome d'un nœud humain : Delta du slot de sortie et enveloppes (D1, D2, SI-35).
  var outcome = NodeOutcome()
  let outSlot = humanOutputSlot(node)
  var meta = canonicalJson(%*{
    "origin": reason,
    "timedOut": timedOut
  })
  if outSlot.len > 0:
    outcome.deltas.add(Delta(
      sourceNode: node.id,
      seqInNode: 0,
      slotId: SlotId(outSlot),
      op: doSet,
      value: cloneJson(payload),
      step: step,
      reason: reason
    ))
  var idx = 0
  for e in g.outgoingEdges(node.id):
    if e.kind == mkError or e.isErrorEdge:
      continue
    outcome.outbound.add(Envelope(
      schemaVersion: CurrentSchemaVersion,
      id: $node.id & "-" & $step & "-" & $e.id & "-" & $idx,
      kind: e.kind,
      channelId: e.channelId,
      fromNode: node.id,
      toNode: some(e.toNode),
      step: step,
      payload: cloneJson(payload),
      interlocutorId: node.interlocutorId,
      meta: meta
    ))
    idx = idx + 1
  result = outcome
