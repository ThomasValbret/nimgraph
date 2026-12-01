## Arbitre d'émission déterministe (admit/truncate/suppress) hors mid-génération (SI-36, AC36.1-AC36.2).
import std/[json, options, strutils]
import ../core/[ids, types, state]
import ./factory_common

const
  EmitAdmit* = "admit"
  EmitTruncate* = "truncate"
  EmitSuppress* = "suppress"

proc truncateAtSentence*(text: string, k: int): string =
  ## Coupe à la première frontière de phrase (`.!?`) après K caractères ; déterministe (SI-36).
  if k < 0:
    return text
  if text.len <= k:
    return text
  var i = k
  while i < text.len:
    let ch = text[i]
    if ch == '.' or ch == '!' or ch == '?':
      return text[0 .. i]
    i = i + 1
  result = text

proc slotStr(st: State, sid: string): string =
  let opt = st.getSlot(SlotId(sid))
  if opt.isNone or opt.get().kind != JString:
    result = ""
  else:
    result = opt.get().getStr()

proc isInterruptActive(text: string): bool =
  let t = text.strip()
  result = t.len > 0 and t != "pass" and t != "none"

proc runSpeechEmit*(ctx: NodeContext, edges: seq[EdgeDef]): NodeOutcome =
  ## Applique la règle d'émission déclarée sur speech + interrupts (SI-36) ; aucune génération.
  let cfg = ctx.node.config
  if cfg.isNil or cfg.kind != JObject:
    return NodeOutcome(err: some(makeError(ekContract, "errSpeechEmitConfig",
      "speech.emit requires config object", ctx.node.id, ctx.step)))
  let rule = if cfg.hasKey("rule") and cfg["rule"].kind == JString: cfg["rule"].getStr().strip()
             else: EmitAdmit
  if not (rule in [EmitAdmit, EmitTruncate, EmitSuppress]):
    return NodeOutcome(err: some(makeError(ekContract, "errSpeechEmitRule",
      "Unknown emission rule '" & rule & "' (admit|truncate|suppress)", ctx.node.id, ctx.step)))
  let speechSlot = if cfg.hasKey("speechSlot") and cfg["speechSlot"].kind == JString:
                     cfg["speechSlot"].getStr() else: "speech"
  let outSlot = if cfg.hasKey("outputSlot") and cfg["outputSlot"].kind == JString:
                  cfg["outputSlot"].getStr() else: "last_act"
  var truncateK = 40
  if cfg.hasKey("truncateAtChars") and cfg["truncateAtChars"].kind == JInt:
    truncateK = int(cfg["truncateAtChars"].getBiggestInt())
  var interruptSlots: seq[string] = @[]
  if cfg.hasKey("interruptSlots") and cfg["interruptSlots"].kind == JArray:
    for it in cfg["interruptSlots"].items:
      if it.kind == JString and it.getStr().len > 0:
        interruptSlots.add(it.getStr())

  let speech = slotStr(ctx.stateSnapshot, speechSlot)
  var activeInterrupts: seq[tuple[slot, text: string]] = @[]
  for sid in interruptSlots:
    let t = slotStr(ctx.stateSnapshot, sid)
    if isInterruptActive(t):
      activeInterrupts.add((sid, t))

  var emitted = speech
  var applied = EmitAdmit
  if activeInterrupts.len > 0:
    case rule
    of EmitAdmit:
      emitted = speech
      applied = EmitAdmit
    of EmitTruncate:
      emitted = truncateAtSentence(speech, truncateK)
      applied = EmitTruncate
    of EmitSuppress:
      emitted = activeInterrupts[0].text
      applied = EmitSuppress
    else:
      discard
  else:
    applied = EmitAdmit
    emitted = speech

  var meta = canonicalJson(%*{
    "emissionRule": rule,
    "applied": applied,
    "interruptCount": activeInterrupts.len,
    "truncateAtChars": truncateK,
    "midGeneration": false
  })
  var outcome = NodeOutcome()
  outcome.deltas.add(Delta(
    sourceNode: ctx.node.id,
    seqInNode: 0,
    slotId: SlotId(outSlot),
    op: doSet,
    value: %emitted,
    step: ctx.step,
    reason: "speech_emit_" & applied
  ))
  let outEnvs = buildNonErrorOutbound(
    ctx.node.id, ctx.step, ctx.node.interlocutorId, edges, %*{"content": emitted}
  )
  for i in 0 ..< outEnvs.len:
    var env = outEnvs[i]
    env.meta = meta
    outcome.outbound.add(env)
  result = outcome

proc makeSpeechEmitRunner*(edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner speech.emit indexé sur arêtes fixes.
  let fixed = edges
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      result = runSpeechEmit(ctx, fixed)
  )

proc makeSpeechEmitRunnerWithMap*(mapBox: EdgeLookupBox): NodeRunner =
  ## Construit un NodeRunner speech.emit via EdgeLookupBox.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = runSpeechEmit(ctx, nodeEdges)
  )
