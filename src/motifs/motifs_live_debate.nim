## Motif débat vif à interruption déterministe (SI-36, SPEC 10, SI-33 floor.log, SI-35 siège humain).
import std/[json]
import ../core/[ids, types]
import ../roles/[factories, speech_emit]
import ./contracts

proc floorSink(id: string, turnsBound: int): NodeDef =
  result = NodeDef(
    id: NodeId(id),
    category: ncMerge,
    factoryId: FactoryMerge,
    writes: @[SlotId("floor_log"), SlotId("turn")],
    config: %*{
      "mergeMode": "concat",
      "outputSlot": "floor_log",
      "sourceSlots": ["floor_log", "last_act"],
      "iterationSlot": "turn",
      "maxIterations": turnsBound
    }
  )

proc buildLiveDebateMotif*(
  prompt: string = "",
  maxTurns: int = 4,
  maxSteps: int = 48,
  emissionRule: string = EmitTruncate,
  truncateAtChars: int = 40,
  includeHumanSeat: bool = false,
  humanDeadlineMs: int64 = 50
): GraphDef =
  ## Débat vif : intention → (humain optionnel) → (parole + intercepteurs) → arbitre ; hors MotifKind (SI-36).
  let stepsBound = if maxSteps > 0: maxSteps else: 48
  let turnsBound = if maxTurns > 0: maxTurns else: 4
  let rule = if emissionRule in [EmitAdmit, EmitTruncate, EmitSuppress]: emissionRule
             else: EmitTruncate

  var slots = @[
    SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
    SlotDecl(id: SlotId("floor_log"), slotType: stString, defaultValue: %""),
    SlotDecl(id: SlotId("intent"), slotType: stString, defaultValue: %""),
    SlotDecl(id: SlotId("speech"), slotType: stString, defaultValue: %""),
    SlotDecl(id: SlotId("interrupt_a"), slotType: stString, defaultValue: %"pass"),
    SlotDecl(id: SlotId("interrupt_b"), slotType: stString, defaultValue: %"pass"),
    SlotDecl(id: SlotId("interrupt_human"), slotType: stString, defaultValue: %"pass"),
    SlotDecl(id: SlotId("last_act"), slotType: stString, defaultValue: %""),
    SlotDecl(id: SlotId("pass_token"), slotType: stString, defaultValue: %"pass"),
    SlotDecl(id: SlotId("turn"), slotType: stInt, defaultValue: %0),
    SlotDecl(id: SlotId("consensus"), slotType: stString, defaultValue: %"")
  ]

  var channels = @[
    ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect),
    ChannelDef(id: ChannelId("floor.log"), semantics: csQueue, capacity: 64)
  ]

  var interruptSlots = %*["interrupt_a", "interrupt_b"]
  if includeHumanSeat:
    interruptSlots.add(%"interrupt_human")

  # speech_fork is a passthrough merge that fans out — use a tiny concat of pass_token
  # Actually fan-out via multiple edges from intent or from human.

  var nodes = @[
    NodeDef(id: NodeId("start"), category: ncStart),
    NodeDef(
      id: NodeId("intent_announce"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: "intent_announcer",
      interlocutorId: InterlocutorId("speaker"),
      reads: @[SlotId("prompt"), SlotId("floor_log"), SlotId("turn")],
      writes: @[SlotId("intent")],
      config: %*{
        "promptTemplate": "Announce brief intent for turn {{slot:turn}} on {{prompt}}. Floor: {{slot:floor_log}}",
        "outputSlot": "intent"
      }
    ),
    NodeDef(
      id: NodeId("speech"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: "speech_orator",
      interlocutorId: InterlocutorId("speaker"),
      reads: @[SlotId("prompt"), SlotId("floor_log"), SlotId("intent")],
      writes: @[SlotId("speech")],
      config: %*{
        "promptTemplate": "Full speech for intent {{slot:intent}} on {{prompt}} | floor: {{slot:floor_log}}",
        "outputSlot": "speech"
      }
    ),
    NodeDef(
      id: NodeId("intercept_a"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: "interceptor",
      interlocutorId: InterlocutorId("interceptor_a"),
      reads: @[SlotId("intent"), SlotId("floor_log")],
      writes: @[SlotId("interrupt_a")],
      config: %*{
        "promptTemplate": "Evaluate intent {{slot:intent}}. Reply pass or interrupt text.",
        "outputSlot": "interrupt_a"
      }
    ),
    NodeDef(
      id: NodeId("intercept_b"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: "interceptor",
      interlocutorId: InterlocutorId("interceptor_b"),
      reads: @[SlotId("intent"), SlotId("floor_log")],
      writes: @[SlotId("interrupt_b")],
      config: %*{
        "promptTemplate": "Evaluate intent {{slot:intent}}. Reply pass or interrupt text.",
        "outputSlot": "interrupt_b"
      }
    ),
    NodeDef(
      id: NodeId("emit_arbiter"),
      category: ncMerge,
      factoryId: FactorySpeechEmit,
      reads: @[SlotId("speech"), SlotId("interrupt_a"), SlotId("interrupt_b"), SlotId("interrupt_human")],
      writes: @[SlotId("last_act")],
      config: %*{
        "joinPolicy": "all_required",
        "rule": rule,
        "truncateAtChars": truncateAtChars,
        "speechSlot": "speech",
        "interruptSlots": interruptSlots,
        "outputSlot": "last_act"
      }
    ),
    floorSink("floor_sink", turnsBound),
    NodeDef(
      id: NodeId("turn_gate"),
      category: ncRouter,
      factoryId: FactoryRouter,
      reads: @[SlotId("turn")],
      config: %*{
        "routes": [{"whenSlot": "turn", "gte": turnsBound, "target": "close_out"}],
        "defaultTarget": "intent_announce"
      }
    ),
    NodeDef(
      id: NodeId("close_out"),
      category: ncMerge,
      factoryId: FactoryMerge,
      reads: @[SlotId("floor_log")],
      writes: @[SlotId("consensus")],
      config: %*{
        "mergeMode": "concat",
        "outputSlot": "consensus",
        "joinPolicy": "first_success"
      }
    ),
    NodeDef(id: NodeId("end"), category: ncEnd)
  ]

  var edges = @[
    EdgeDef(id: EdgeId("e_start"), fromNode: NodeId("start"), toNode: NodeId("intent_announce"),
      kind: mkControl, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_speech_emit"), fromNode: NodeId("speech"), toNode: NodeId("emit_arbiter"),
      kind: mkData, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_ia_emit"), fromNode: NodeId("intercept_a"), toNode: NodeId("emit_arbiter"),
      kind: mkData, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_ib_emit"), fromNode: NodeId("intercept_b"), toNode: NodeId("emit_arbiter"),
      kind: mkData, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_emit_floor"), fromNode: NodeId("emit_arbiter"), toNode: NodeId("floor_sink"),
      kind: mkData, channelId: ChannelId("floor.log")),
    EdgeDef(id: EdgeId("e_floor_gate"), fromNode: NodeId("floor_sink"), toNode: NodeId("turn_gate"),
      kind: mkControl, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_gate_intent"), fromNode: NodeId("turn_gate"), toNode: NodeId("intent_announce"),
      kind: mkControl, channelId: ChannelId("ch_direct"), meta: %*{"loopBack": true}),
    EdgeDef(id: EdgeId("e_gate_close"), fromNode: NodeId("turn_gate"), toNode: NodeId("close_out"),
      kind: mkControl, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_close_end"), fromNode: NodeId("close_out"), toNode: NodeId("end"),
      kind: mkControl, channelId: ChannelId("ch_direct"))
  ]

  if includeHumanSeat:
    # Siège humain seul après intention (échéance SI-35) ; ne bloque pas la parole concurrente.
    nodes.add(NodeDef(
      id: NodeId("human_seat"),
      category: ncHuman,
      writes: @[SlotId("interrupt_human")],
      config: %*{
        "outputSlot": "interrupt_human",
        "deadlineMs": humanDeadlineMs,
        "onTimeout": "default",
        "defaultPayload": "pass"
      }
    ))
    edges.add(EdgeDef(id: EdgeId("e_intent_human"), fromNode: NodeId("intent_announce"),
      toNode: NodeId("human_seat"), kind: mkControl, channelId: ChannelId("ch_direct")))
    edges.add(EdgeDef(id: EdgeId("e_human_speech"), fromNode: NodeId("human_seat"),
      toNode: NodeId("speech"), kind: mkControl, channelId: ChannelId("ch_direct")))
    edges.add(EdgeDef(id: EdgeId("e_human_ia"), fromNode: NodeId("human_seat"),
      toNode: NodeId("intercept_a"), kind: mkControl, channelId: ChannelId("ch_direct")))
    edges.add(EdgeDef(id: EdgeId("e_human_ib"), fromNode: NodeId("human_seat"),
      toNode: NodeId("intercept_b"), kind: mkControl, channelId: ChannelId("ch_direct")))
  else:
    edges.add(EdgeDef(id: EdgeId("e_intent_speech"), fromNode: NodeId("intent_announce"),
      toNode: NodeId("speech"), kind: mkControl, channelId: ChannelId("ch_direct")))
    edges.add(EdgeDef(id: EdgeId("e_intent_ia"), fromNode: NodeId("intent_announce"),
      toNode: NodeId("intercept_a"), kind: mkControl, channelId: ChannelId("ch_direct")))
    edges.add(EdgeDef(id: EdgeId("e_intent_ib"), fromNode: NodeId("intent_announce"),
      toNode: NodeId("intercept_b"), kind: mkControl, channelId: ChannelId("ch_direct")))


  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_live_debate",
    name: "Live Debate with Deterministic Interruption",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: slots,
    channels: channels,
    nodes: nodes,
    edges: edges,
    meta: %*{
      "motif": "liveDebate",
      "si36": true,
      "floorLogChannel": "floor.log",
      "floorLogSemantics": "csQueue",
      "emissionRule": rule,
      "truncateAtChars": truncateAtChars,
      "includeHumanSeat": includeHumanSeat,
      "costModel": {
        "speaker": "one_intent_call_plus_one_speech_call_per_turn",
        "interceptor": "one_evaluation_per_interceptor_per_turn"
      },
      "maxTurns": turnsBound
    }
  )
  result = attachMotifContracts(result, "liveDebate")
