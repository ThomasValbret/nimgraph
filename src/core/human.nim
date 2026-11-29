## Porte humaine du noyau : attente d'entrée externe, validation contre le contrat sortant et confirmation hôte injectée (C9.2-C9.4, AC9.1, AC9.2).
import std/[json, options]
import ./[ids, types, graph, payload, state]

const
  HumanWaitingCode* = "errHumanInputWaiting"
  HumanContractCode* = "errHumanInputContract"
  HumanDeniedCode* = "errHostConfirmationDenied"

type
  HumanGateState* = enum
    hgsReady = "ready"
    hgsWaiting = "waiting"
    hgsRefused = "refused"
    hgsDenied = "denied"

  HumanGateDecision* = object
    state*: HumanGateState
    payload*: JsonNode
    confirmed*: bool
    error*: Option[RuntimeError]

proc humanOutputSlot*(n: NodeDef): string =
  ## Retourne le slot de sortie déclaré d'un nœud humain (config.outputSlot, sinon premier slot écrit).
  if not n.config.isNil and n.config.kind == JObject and n.config.hasKey("outputSlot") and
     n.config["outputSlot"].kind == JString and n.config["outputSlot"].getStr().len > 0:
    result = n.config["outputSlot"].getStr()
  elif n.writes.len > 0:
    result = $n.writes[0]
  else:
    result = ""

proc evaluateHumanGate*(g: GraphDef, node: NodeDef, runId: RunId, step: int,
                        port: Option[HumanInputPort]): HumanGateDecision =
  ## Décide l'état d'un nœud ncHuman : attente, refus d'entrée non conforme, refus hôte ou entrée prête (C9.2-C9.4).
  if port.isNone or port.get().poll.isNil:
    return HumanGateDecision(state: hgsWaiting, payload: newJNull(), error: none(RuntimeError))
  let polled = port.get().poll(runId, node.id)
  if polled.error.isSome:
    return HumanGateDecision(state: hgsRefused, payload: newJNull(), error: polled.error)
  if not polled.found or polled.payload.isNil:
    return HumanGateDecision(state: hgsWaiting, payload: newJNull(), error: none(RuntimeError))
  let pl = canonicalJson(polled.payload)
  for e in g.outgoingEdges(node.id):
    if e.kind == mkError or e.isErrorEdge or e.payloadContract.isNone:
      continue
    let v = validatePayload(e.payloadContract.get(), pl)
    if v.isSome:
      let ve = v.get()
      return HumanGateDecision(state: hgsRefused, payload: pl, error: some(makeError(
        ekContract, HumanContractCode,
        "Human input refused by outgoing edge contract '" & $e.id & "': " & ve.message,
        node.id, step, meta = canonicalJson(%*{"edgeId": $e.id, "contractCode": ve.code}))))
  if node.payloadContract.isSome:
    let v = validatePayload(node.payloadContract.get(), pl)
    if v.isSome:
      return HumanGateDecision(state: hgsRefused, payload: pl, error: some(makeError(
        ekContract, HumanContractCode,
        "Human input refused by node contract: " & v.get().message, node.id, step)))
  var confirmed = false
  if not port.get().confirm.isNil:
    let c = port.get().confirm(runId, node.id, pl)
    if not c.approved:
      return HumanGateDecision(state: hgsDenied, payload: pl, error: some(makeError(
        ekContract, HumanDeniedCode,
        "Host confirmation denied for human node '" & $node.id & "': " & c.reason,
        node.id, step)))
    confirmed = true
  result = HumanGateDecision(state: hgsReady, payload: pl, confirmed: confirmed, error: none(RuntimeError))

proc buildHumanOutcome*(g: GraphDef, node: NodeDef, step: int, payload: JsonNode): NodeOutcome =
  ## Construit le NodeOutcome d'un nœud humain : Delta du slot de sortie et enveloppes sur les arêtes non-erreur (D1, D2).
  var outcome = NodeOutcome()
  let outSlot = humanOutputSlot(node)
  if outSlot.len > 0:
    outcome.deltas.add(Delta(
      sourceNode: node.id,
      seqInNode: 0,
      slotId: SlotId(outSlot),
      op: doSet,
      value: cloneJson(payload),
      step: step,
      reason: "human_input"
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
      meta: newJNull()
    ))
    idx = idx + 1
  result = outcome
