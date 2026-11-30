## Fabriques des motifs linéaires et fan-out/fan-in (SPEC 10.1–10.3, C11.3, SI-21).
import std/[json, options]
import ../core/[ids, types]
import ../roles/factories
import ./contracts

proc buildSequentialMotif*(prompt: string = "", maxSteps: int = 16): GraphDef =
  ## Construit le motif séquentiel start -> step_a -> step_b -> step_c -> end (SPEC 10.1).
  let stepsBound = if maxSteps > 0: maxSteps else: 16
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_sequential",
    name: "Sequential Chain Motif",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
      SlotDecl(id: SlotId("slot_a"), slotType: stString),
      SlotDecl(id: SlotId("slot_b"), slotType: stString),
      SlotDecl(id: SlotId("slot_c"), slotType: stString)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(
        id: NodeId("step_a"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "architect",
        interlocutorId: InterlocutorId("architect"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("slot_a")],
        config: %*{"promptTemplate": "Analyze: {{prompt}}", "outputSlot": "slot_a"}
      ),
      NodeDef(
        id: NodeId("step_b"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "developer",
        interlocutorId: InterlocutorId("developer"),
        reads: @[SlotId("slot_a")],
        writes: @[SlotId("slot_b")],
        config: %*{"promptTemplate": "Implement from: {{slot:slot_a}}", "outputSlot": "slot_b"}
      ),
      NodeDef(
        id: NodeId("step_c"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "reviewer",
        interlocutorId: InterlocutorId("reviewer"),
        reads: @[SlotId("slot_b")],
        writes: @[SlotId("slot_c")],
        config: %*{"promptTemplate": "Review: {{slot:slot_b}}", "outputSlot": "slot_c"}
      ),
      NodeDef(id: NodeId("end"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("step_a"), kind: mkControl, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("step_a"), toNode: NodeId("step_b"), kind: mkData, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("step_b"), toNode: NodeId("step_c"), kind: mkData, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("step_c"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_direct"))
    ],
    meta: %*{"motif": "sequential"}
  )
  result = attachMotifContracts(result, "sequential")

proc buildRouterMotif*(prompt: string = "", routeChoice: string = "alpha", maxSteps: int = 16): GraphDef =
  ## Construit le motif de routage conditionnel via ncRouter (SPEC 10.2).
  let stepsBound = if maxSteps > 0: maxSteps else: 16
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_router",
    name: "Conditional Router Motif",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
      SlotDecl(id: SlotId("route_choice"), slotType: stString, defaultValue: %routeChoice),
      SlotDecl(id: SlotId("chosen"), slotType: stString)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(
        id: NodeId("route_decider"),
        category: ncRouter,
        factoryId: FactoryRouter,
        reads: @[SlotId("route_choice")],
        config: %*{
          "routes": [
            {"whenSlot": "route_choice", "equals": "alpha", "target": "branch_alpha"},
            {"whenSlot": "route_choice", "equals": "beta", "target": "branch_beta"}
          ]
        }
      ),
      NodeDef(
        id: NodeId("branch_alpha"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "architect",
        interlocutorId: InterlocutorId("architect"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("chosen")],
        config: %*{"promptTemplate": "Alpha branch: {{prompt}}", "outputSlot": "chosen"}
      ),
      NodeDef(
        id: NodeId("branch_beta"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "developer",
        interlocutorId: InterlocutorId("developer"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("chosen")],
        config: %*{"promptTemplate": "Beta branch: {{prompt}}", "outputSlot": "chosen"}
      ),
      NodeDef(id: NodeId("end"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("route_decider"), kind: mkControl, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("route_decider"), toNode: NodeId("branch_alpha"), kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("route_choice"))),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("route_decider"), toNode: NodeId("branch_beta"), kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("route_choice"))),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("branch_alpha"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e5"), fromNode: NodeId("branch_beta"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch_direct"))
    ],
    meta: %*{"motif": "router"}
  )
  result = attachMotifContracts(result, "router")

proc buildFanOutFanInMotif*(prompt: string = "", maxSteps: int = 16): GraphDef =
  ## Construit le motif fanOutFanIn avec csBroadcast, branches isolées et csBarrier + ncMerge (SPEC 10.3).
  let stepsBound = if maxSteps > 0: maxSteps else: 16
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_fan_out_fan_in",
    name: "FanOut-FanIn Barrier Motif",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
      SlotDecl(id: SlotId("branch_a"), slotType: stString),
      SlotDecl(id: SlotId("branch_b"), slotType: stString),
      SlotDecl(id: SlotId("branch_c"), slotType: stString),
      SlotDecl(id: SlotId("merged_branches"), slotType: stString)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_bcast"), semantics: csBroadcast),
      ChannelDef(id: ChannelId("ch_barrier"), semantics: csBarrier),
      ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(
        id: NodeId("worker_a"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "architect",
        interlocutorId: InterlocutorId("architect"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("branch_a")],
        config: %*{"promptTemplate": "Branch A: {{prompt}}", "outputSlot": "branch_a"}
      ),
      NodeDef(
        id: NodeId("worker_b"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "developer",
        interlocutorId: InterlocutorId("developer"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("branch_b")],
        config: %*{"promptTemplate": "Branch B: {{prompt}}", "outputSlot": "branch_b"}
      ),
      NodeDef(
        id: NodeId("worker_c"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "reviewer",
        interlocutorId: InterlocutorId("reviewer"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("branch_c")],
        config: %*{"promptTemplate": "Branch C: {{prompt}}", "outputSlot": "branch_c"}
      ),
      NodeDef(
        id: NodeId("barrier_merge"),
        category: ncMerge,
        factoryId: FactoryMerge,
        reads: @[SlotId("branch_a"), SlotId("branch_b"), SlotId("branch_c")],
        writes: @[SlotId("merged_branches")],
        config: %*{"outputSlot": "merged_branches", "mergeMode": "object"}
      ),
      NodeDef(id: NodeId("end"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("worker_a"), kind: mkControl, channelId: ChannelId("ch_bcast")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("start"), toNode: NodeId("worker_b"), kind: mkControl, channelId: ChannelId("ch_bcast")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("start"), toNode: NodeId("worker_c"), kind: mkControl, channelId: ChannelId("ch_bcast")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("worker_a"), toNode: NodeId("barrier_merge"), kind: mkData, channelId: ChannelId("ch_barrier")),
      EdgeDef(id: EdgeId("e5"), fromNode: NodeId("worker_b"), toNode: NodeId("barrier_merge"), kind: mkData, channelId: ChannelId("ch_barrier")),
      EdgeDef(id: EdgeId("e6"), fromNode: NodeId("worker_c"), toNode: NodeId("barrier_merge"), kind: mkData, channelId: ChannelId("ch_barrier")),
      EdgeDef(id: EdgeId("e7"), fromNode: NodeId("barrier_merge"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_direct"))
    ],
    meta: %*{"motif": "fanOutFanIn"}
  )
  result = attachMotifContracts(result, "fanOutFanIn")

