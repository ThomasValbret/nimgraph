## Motif débat à arbitrage de locuteur (W5.3, SPEC 10, C1, R31, R34) — floor.log via csQueue (SI-33).
import std/[json, options, strutils]
import ../core/[ids, types]
import ../roles/factories
import ./contracts

proc floorSinkNode(id: string, turnsBound: int): NodeDef =
  ## Puits de tribune par siège : concat floor_log+last_act, incrément turn (évite jpFirstSuccess verrouillé, C7).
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

proc buildDebateArbitrationMotif*(
  prompt: string = "",
  maxTurns: int = 8,
  maxSteps: int = 48,
  includeDuel: bool = false
): GraphDef =
  ## Construit un débat à tours arbitrés : modérateur-sélecteur, ncRouter, sièges déclarés, passe typée (W5.3).
  let stepsBound = if maxSteps > 0: maxSteps else: 48
  let turnsBound = if maxTurns > 0: maxTurns else: 8
  let selectVals = speakerSelectionValues(includeDuel)

  var slots = @[
    SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
    SlotDecl(id: SlotId("floor_log"), slotType: stString, defaultValue: %""),
    SlotDecl(id: SlotId("selection"), slotType: stString, defaultValue: %""),
    SlotDecl(id: SlotId("last_act"), slotType: stString, defaultValue: %""),
    SlotDecl(id: SlotId("pass_token"), slotType: stString, defaultValue: %"pass"),
    SlotDecl(id: SlotId("turn"), slotType: stInt, defaultValue: %0),
    SlotDecl(id: SlotId("consensus"), slotType: stString, defaultValue: %"")
  ]

  var channels = @[
    ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect),
    # SI-33 : floor.log — journal ordonné ; csAppendLog non ratifié (I6) → csQueue nommé.
    ChannelDef(id: ChannelId("floor.log"), semantics: csQueue, capacity: 64)
  ]

  var routes = newJArray()
  routes.add(%*{"whenSlot": "selection", "equals": SelectCloturer, "target": "close_out"})
  routes.add(%*{"whenSlot": "selection", "equals": SelectContinuerArchitect, "target": "seat_architect"})
  routes.add(%*{"whenSlot": "selection", "equals": SelectContinuerReviewer, "target": "seat_reviewer"})
  routes.add(%*{"whenSlot": "selection", "equals": SelectContinuerPass, "target": "typed_pass"})
  if includeDuel:
    routes.add(%*{"whenSlot": "selection", "equals": SelectContinuerDuelA, "target": "seat_duel_a"})
    routes.add(%*{"whenSlot": "selection", "equals": SelectContinuerDuelB, "target": "seat_duel_b"})

  var nodes = @[
    NodeDef(id: NodeId("start"), category: ncStart),
    NodeDef(
      id: NodeId("moderator_select"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: "moderator_selector",
      interlocutorId: InterlocutorId("moderator"),
      reads: @[SlotId("prompt"), SlotId("floor_log"), SlotId("turn")],
      writes: @[SlotId("selection")],
      payloadContract: some(speakerSelectContract(includeDuel)),
      config: %*{
        "promptTemplate": (
          "Select next speaker for turn {{slot:turn}} on {{prompt}}. " &
          "Floor so far: {{slot:floor_log}}. " &
          "Reply with exactly one of: " & selectVals.join(", ")
        ),
        "outputSlot": "selection"
      }
    ),
    NodeDef(
      id: NodeId("arb_router"),
      category: ncRouter,
      factoryId: FactoryRouter,
      reads: @[SlotId("selection")],
      config: %*{
        "routes": routes,
        "defaultTarget": "close_out"
      }
    ),
    NodeDef(
      id: NodeId("seat_architect"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: "architect",
      interlocutorId: InterlocutorId("architect"),
      reads: @[SlotId("prompt"), SlotId("floor_log")],
      writes: @[SlotId("last_act")],
      config: %*{
        "promptTemplate": "Architect speak on {{prompt}} | floor: {{slot:floor_log}}",
        "outputSlot": "last_act"
      }
    ),
    NodeDef(
      id: NodeId("seat_reviewer"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: "reviewer",
      interlocutorId: InterlocutorId("reviewer"),
      reads: @[SlotId("prompt"), SlotId("floor_log")],
      writes: @[SlotId("last_act")],
      config: %*{
        "promptTemplate": "Reviewer speak on {{prompt}} | floor: {{slot:floor_log}}",
        "outputSlot": "last_act"
      }
    ),
    NodeDef(
      id: NodeId("typed_pass"),
      category: ncMerge,
      factoryId: FactoryMerge,
      reads: @[SlotId("pass_token")],
      writes: @[SlotId("last_act")],
      config: %*{
        "mergeMode": "concat",
        "outputSlot": "last_act"
      }
    ),
    floorSinkNode("floor_sink_arch", turnsBound),
    floorSinkNode("floor_sink_rev", turnsBound),
    floorSinkNode("floor_sink_pass", turnsBound),
    NodeDef(
      id: NodeId("turn_gate"),
      category: ncRouter,
      factoryId: FactoryRouter,
      reads: @[SlotId("turn")],
      config: %*{
        "routes": [
          {"whenSlot": "turn", "gte": turnsBound, "target": "close_out"}
        ],
        "defaultTarget": "moderator_select"
      }
    ),
    NodeDef(
      id: NodeId("close_out"),
      category: ncMerge,
      factoryId: FactoryMerge,
      reads: @[SlotId("selection"), SlotId("floor_log")],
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
    EdgeDef(id: EdgeId("e_start"), fromNode: NodeId("start"), toNode: NodeId("moderator_select"),
      kind: mkControl, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_mod_r"), fromNode: NodeId("moderator_select"), toNode: NodeId("arb_router"),
      kind: mkData, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_r_arch"), fromNode: NodeId("arb_router"), toNode: NodeId("seat_architect"),
      kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("selection"))),
    EdgeDef(id: EdgeId("e_r_rev"), fromNode: NodeId("arb_router"), toNode: NodeId("seat_reviewer"),
      kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("selection"))),
    EdgeDef(id: EdgeId("e_r_pass"), fromNode: NodeId("arb_router"), toNode: NodeId("typed_pass"),
      kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("selection"))),
    EdgeDef(id: EdgeId("e_r_close"), fromNode: NodeId("arb_router"), toNode: NodeId("close_out"),
      kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("selection"))),
    EdgeDef(id: EdgeId("e_arch_floor"), fromNode: NodeId("seat_architect"), toNode: NodeId("floor_sink_arch"),
      kind: mkData, channelId: ChannelId("floor.log")),
    EdgeDef(id: EdgeId("e_rev_floor"), fromNode: NodeId("seat_reviewer"), toNode: NodeId("floor_sink_rev"),
      kind: mkData, channelId: ChannelId("floor.log")),
    EdgeDef(id: EdgeId("e_pass_floor"), fromNode: NodeId("typed_pass"), toNode: NodeId("floor_sink_pass"),
      kind: mkData, channelId: ChannelId("floor.log")),
    EdgeDef(id: EdgeId("e_arch_gate"), fromNode: NodeId("floor_sink_arch"), toNode: NodeId("turn_gate"),
      kind: mkControl, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_rev_gate"), fromNode: NodeId("floor_sink_rev"), toNode: NodeId("turn_gate"),
      kind: mkControl, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_pass_gate"), fromNode: NodeId("floor_sink_pass"), toNode: NodeId("turn_gate"),
      kind: mkControl, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_gate_mod"), fromNode: NodeId("turn_gate"), toNode: NodeId("moderator_select"),
      kind: mkControl, channelId: ChannelId("ch_direct"), meta: %*{"loopBack": true}),
    EdgeDef(id: EdgeId("e_gate_close"), fromNode: NodeId("turn_gate"), toNode: NodeId("close_out"),
      kind: mkControl, channelId: ChannelId("ch_direct")),
    EdgeDef(id: EdgeId("e_close_end"), fromNode: NodeId("close_out"), toNode: NodeId("end"),
      kind: mkControl, channelId: ChannelId("ch_direct"))
  ]

  if includeDuel:
    nodes.add(NodeDef(
      id: NodeId("seat_duel_a"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: "architect",
      interlocutorId: InterlocutorId("duel_a"),
      reads: @[SlotId("prompt"), SlotId("floor_log")],
      writes: @[SlotId("last_act")],
      config: %*{
        "promptTemplate": "Duel A on {{prompt}} | floor: {{slot:floor_log}}",
        "outputSlot": "last_act"
      }
    ))
    nodes.add(NodeDef(
      id: NodeId("seat_duel_b"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: "reviewer",
      interlocutorId: InterlocutorId("duel_b"),
      reads: @[SlotId("prompt"), SlotId("floor_log")],
      writes: @[SlotId("last_act")],
      config: %*{
        "promptTemplate": "Duel B on {{prompt}} | floor: {{slot:floor_log}}",
        "outputSlot": "last_act"
      }
    ))
    nodes.add(floorSinkNode("floor_sink_duel_a", turnsBound))
    nodes.add(floorSinkNode("floor_sink_duel_b", turnsBound))
    edges.add(EdgeDef(id: EdgeId("e_r_duel_a"), fromNode: NodeId("arb_router"), toNode: NodeId("seat_duel_a"),
      kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("selection"))))
    edges.add(EdgeDef(id: EdgeId("e_r_duel_b"), fromNode: NodeId("arb_router"), toNode: NodeId("seat_duel_b"),
      kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("selection"))))
    edges.add(EdgeDef(id: EdgeId("e_duel_a_floor"), fromNode: NodeId("seat_duel_a"), toNode: NodeId("floor_sink_duel_a"),
      kind: mkData, channelId: ChannelId("floor.log")))
    edges.add(EdgeDef(id: EdgeId("e_duel_b_floor"), fromNode: NodeId("seat_duel_b"), toNode: NodeId("floor_sink_duel_b"),
      kind: mkData, channelId: ChannelId("floor.log")))
    edges.add(EdgeDef(id: EdgeId("e_duel_a_gate"), fromNode: NodeId("floor_sink_duel_a"), toNode: NodeId("turn_gate"),
      kind: mkControl, channelId: ChannelId("ch_direct")))
    edges.add(EdgeDef(id: EdgeId("e_duel_b_gate"), fromNode: NodeId("floor_sink_duel_b"), toNode: NodeId("turn_gate"),
      kind: mkControl, channelId: ChannelId("ch_direct")))

  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_debate_arbitration",
    name: "Speaker-Arbitration Debate Motif",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: slots,
    channels: channels,
    nodes: nodes,
    edges: edges,
    meta: %*{
      "motif": "debateArbitration",
      "w5_3": true,
      "floorLogChannel": "floor.log",
      "floorLogSemantics": "csQueue",
      "floorLogNote": "SI-33: csAppendLog not in closed ChannelSemantics; composed as named csQueue",
      "costModel": "one_moderator_call_per_turn",
      "maxTurns": turnsBound,
      "includeDuel": includeDuel,
      "selectionEnum": selectVals
    }
  )
  result = attachMotifContracts(result, "debateArbitration")
