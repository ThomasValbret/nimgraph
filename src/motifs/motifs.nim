# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Fabriques composables des huit motifs canoniques sur les trois plans et canaux (D1, I6, R1, R2, R15, R31, R34, SPEC 10).
import std/[json, options]
import ../core/[ids, types]
import ../roles/factories
import ./contracts

export contracts

type
  MotifKind* = enum
    mkSequential = "sequential"
    mkRouter = "router"
    mkFanOutFanIn = "fanOutFanIn"
    mkCritiqueLoop = "critiqueLoop"
    mkToolLoop = "toolLoop"
    mkSupervisor = "supervisor"
    mkConcurrentPanel = "concurrentPanel"
    mkDebate = "debate"

  MotifInfo* = object
    kind*: MotifKind
    name*: string
    description*: string
    hasCycles*: bool

  MotifBuildResult* = object
    ok*: bool
    graph*: GraphDef
    error*: Option[RuntimeError]

proc listMotifs*(): seq[MotifInfo] =
  ## Retourne la liste ordonnée des huit motifs composables canoniques (SPEC 10).
  result = @[
    MotifInfo(
      kind: mkSequential,
      name: "sequential",
      description: "Linear chain start -> step_a -> step_b -> step_c -> end over csDirect.",
      hasCycles: false
    ),
    MotifInfo(
      kind: mkRouter,
      name: "router",
      description: "Conditional branching via ncRouter to branch_alpha or branch_beta.",
      hasCycles: false
    ),
    MotifInfo(
      kind: mkFanOutFanIn,
      name: "fanOutFanIn",
      description: "csBroadcast fan-out across concurrent workers joined by csBarrier + ncMerge.",
      hasCycles: false
    ),
    MotifInfo(
      kind: mkCritiqueLoop,
      name: "critiqueLoop",
      description: "Bounded producer/critic refinement loop gated by State slots and ncRouter.",
      hasCycles: true
    ),
    MotifInfo(
      kind: mkToolLoop,
      name: "toolLoop",
      description: "Bounded planner (ncLlm) <-> tool (ncTool, R15) <-> router loop to synthesizer.",
      hasCycles: true
    ),
    MotifInfo(
      kind: mkSupervisor,
      name: "supervisor",
      description: "Moderator supervisor delegates to concurrent specialists and synthesizes.",
      hasCycles: false
    ),
    MotifInfo(
      kind: mkConcurrentPanel,
      name: "concurrentPanel",
      description: "Multi-interlocutor concurrent panel over csBroadcast + csBarrier + ncMerge.",
      hasCycles: false
    ),
    MotifInfo(
      kind: mkDebate,
      name: "debate",
      description: "Multi-round structured debate with csBarrier round merge and moderator consensus.",
      hasCycles: true
    )
  ]

proc parseMotifKind*(name: string): Option[MotifKind] =
  ## Parse strictement un nom de motif canonique parmi les huit motifs (SPEC 10).
  case name
  of "sequential": result = some(mkSequential)
  of "router": result = some(mkRouter)
  of "fanOutFanIn": result = some(mkFanOutFanIn)
  of "critiqueLoop": result = some(mkCritiqueLoop)
  of "toolLoop": result = some(mkToolLoop)
  of "supervisor": result = some(mkSupervisor)
  of "concurrentPanel": result = some(mkConcurrentPanel)
  of "debate": result = some(mkDebate)
  else: result = none(MotifKind)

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

proc buildCritiqueLoopMotif*(prompt: string = "", maxIterations: int = 2, maxSteps: int = 24): GraphDef =
  ## Construit le motif critiqueLoop borné par State slots et ncRouter (R31, SPEC 10.4).
  let stepsBound = if maxSteps > 0: maxSteps else: 24
  let itersBound = if maxIterations > 0: maxIterations else: 2
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_critique_loop",
    name: "CritiqueLoop Bounded Refinement Motif",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
      SlotDecl(id: SlotId("draft"), slotType: stString),
      SlotDecl(id: SlotId("critique"), slotType: stString, defaultValue: %""),
      SlotDecl(id: SlotId("iteration"), slotType: stInt, defaultValue: %0),
      SlotDecl(id: SlotId("approved"), slotType: stBool, defaultValue: %false)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(
        id: NodeId("producer"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "developer",
        interlocutorId: InterlocutorId("developer"),
        reads: @[SlotId("prompt"), SlotId("critique")],
        writes: @[SlotId("draft")],
        config: %*{
          "promptTemplate": "Draft for {{prompt}} (prior critique: {{slot:critique}})",
          "outputSlot": "draft"
        }
      ),
      NodeDef(
        id: NodeId("critic"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "reviewer",
        interlocutorId: InterlocutorId("reviewer"),
        reads: @[SlotId("draft"), SlotId("iteration")],
        writes: @[SlotId("critique"), SlotId("iteration"), SlotId("approved")],
        config: %*{
          "promptTemplate": "Critique draft: {{slot:draft}}",
          "outputSlot": "critique",
          "iterationSlot": "iteration",
          "approvedSlot": "approved",
          "maxIterations": itersBound,
          "approveOnIteration": itersBound
        }
      ),
      NodeDef(
        id: NodeId("loop_gate"),
        category: ncRouter,
        factoryId: FactoryRouter,
        reads: @[SlotId("approved")],
        config: %*{
          "routes": [
            {"whenSlot": "approved", "equals": true, "target": "end"},
            {"whenSlot": "approved", "equals": false, "target": "producer"}
          ]
        }
      ),
      NodeDef(id: NodeId("end"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("producer"), kind: mkControl, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("producer"), toNode: NodeId("critic"), kind: mkData, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("critic"), toNode: NodeId("loop_gate"), kind: mkData, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("loop_gate"), toNode: NodeId("producer"), kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("approved")), meta: %*{"loopBack": true}),
      EdgeDef(id: EdgeId("e5"), fromNode: NodeId("loop_gate"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("approved")))
    ],
    meta: %*{"motif": "critiqueLoop"}
  )
  result = attachMotifContracts(result, "critiqueLoop")

proc buildToolLoopMotif*(prompt: string = "", toolName: string = "doc_search",
                         toolArgs: JsonNode = nil, maxIterations: int = 1,
                         maxSteps: int = 24): GraphDef =
  ## Construit le motif toolLoop avec arête dédiée ncLlm -> ncTool (R15, R31, SPEC 10.5).
  let stepsBound = if maxSteps > 0: maxSteps else: 24
  let itersBound = if maxIterations > 0: maxIterations else: 1
  let effectiveArgs = if toolArgs.isNil or toolArgs.kind == JNull:
                        %*{"query": "nimgraph", "path": ".", "limit": 2}
                      else:
                        canonicalJson(toolArgs)
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_tool_loop",
    name: "ToolLoop Bounded LLM-Tool Motif",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
      SlotDecl(id: SlotId("plan"), slotType: stString),
      SlotDecl(id: SlotId("tool_result"), slotType: stJsonObject),
      SlotDecl(id: SlotId("tool_iteration"), slotType: stInt, defaultValue: %0),
      SlotDecl(id: SlotId("tool_done"), slotType: stBool, defaultValue: %false),
      SlotDecl(id: SlotId("answer"), slotType: stString)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(
        id: NodeId("planner"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "researcher",
        interlocutorId: InterlocutorId("researcher"),
        reads: @[SlotId("prompt"), SlotId("tool_iteration")],
        writes: @[SlotId("plan"), SlotId("tool_iteration"), SlotId("tool_done")],
        config: %*{
          "promptTemplate": "Plan query for: {{prompt}}",
          "outputSlot": "plan",
          "iterationSlot": "tool_iteration",
          "approvedSlot": "tool_done",
          "maxIterations": itersBound,
          "approveOnIteration": itersBound
        }
      ),
      NodeDef(
        id: NodeId("tool_exec"),
        category: ncTool,
        factoryId: FactoryTool,
        roleId: "researcher",
        toolName: toolName,
        interlocutorId: InterlocutorId("researcher"),
        reads: @[SlotId("prompt"), SlotId("plan")],
        writes: @[SlotId("tool_result")],
        config: %*{
          "toolName": toolName,
          "toolArgs": effectiveArgs,
          "outputSlot": "tool_result"
        }
      ),
      NodeDef(
        id: NodeId("tool_gate"),
        category: ncRouter,
        factoryId: FactoryRouter,
        reads: @[SlotId("tool_done")],
        config: %*{
          "routes": [
            {"whenSlot": "tool_done", "equals": true, "target": "synthesizer"},
            {"whenSlot": "tool_done", "equals": false, "target": "planner"}
          ]
        }
      ),
      NodeDef(
        id: NodeId("synthesizer"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "researcher",
        interlocutorId: InterlocutorId("researcher"),
        reads: @[SlotId("tool_result")],
        writes: @[SlotId("answer")],
        config: %*{
          "promptTemplate": "Summarize findings: {{slot:tool_result}}",
          "outputSlot": "answer"
        }
      ),
      NodeDef(id: NodeId("end"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("planner"), kind: mkControl, channelId: ChannelId("ch_direct")),
      # R15 : arête tool dédiée entre ncLlm et ncTool
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("planner"), toNode: NodeId("tool_exec"), kind: mkData, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("tool_exec"), toNode: NodeId("tool_gate"), kind: mkData, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("tool_gate"), toNode: NodeId("planner"), kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("tool_done")), meta: %*{"loopBack": true}),
      EdgeDef(id: EdgeId("e5"), fromNode: NodeId("tool_gate"), toNode: NodeId("synthesizer"), kind: mkData, channelId: ChannelId("ch_direct"), slotId: some(SlotId("tool_done"))),
      EdgeDef(id: EdgeId("e6"), fromNode: NodeId("synthesizer"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_direct"))
    ],
    meta: %*{"motif": "toolLoop"}
  )
  result = attachMotifContracts(result, "toolLoop")

proc buildSupervisorMotif*(prompt: string = "", maxSteps: int = 24): GraphDef =
  ## Construit le motif superviseur déléguant aux travailleurs spécialisés via csBroadcast + csBarrier (SPEC 10.6).
  let stepsBound = if maxSteps > 0: maxSteps else: 24
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_supervisor",
    name: "Supervisor Delegation Motif",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
      SlotDecl(id: SlotId("plan"), slotType: stString),
      SlotDecl(id: SlotId("arch_report"), slotType: stString),
      SlotDecl(id: SlotId("dev_report"), slotType: stString),
      SlotDecl(id: SlotId("worker_reports"), slotType: stString),
      SlotDecl(id: SlotId("final_decision"), slotType: stString)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect),
      ChannelDef(id: ChannelId("ch_bcast"), semantics: csBroadcast),
      ChannelDef(id: ChannelId("ch_barrier"), semantics: csBarrier)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(
        id: NodeId("supervisor_plan"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "moderator",
        interlocutorId: InterlocutorId("moderator"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("plan")],
        config: %*{"promptTemplate": "Delegate plan for: {{prompt}}", "outputSlot": "plan"}
      ),
      NodeDef(
        id: NodeId("worker_arch"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "architect",
        interlocutorId: InterlocutorId("architect"),
        reads: @[SlotId("plan")],
        writes: @[SlotId("arch_report")],
        config: %*{"promptTemplate": "Architect task: {{slot:plan}}", "outputSlot": "arch_report"}
      ),
      NodeDef(
        id: NodeId("worker_dev"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "developer",
        interlocutorId: InterlocutorId("developer"),
        reads: @[SlotId("plan")],
        writes: @[SlotId("dev_report")],
        config: %*{"promptTemplate": "Developer task: {{slot:plan}}", "outputSlot": "dev_report"}
      ),
      NodeDef(
        id: NodeId("barrier"),
        category: ncMerge,
        factoryId: FactoryMerge,
        reads: @[SlotId("arch_report"), SlotId("dev_report")],
        writes: @[SlotId("worker_reports")],
        config: %*{"outputSlot": "worker_reports", "mergeMode": "object"}
      ),
      NodeDef(
        id: NodeId("supervisor_synth"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "moderator",
        interlocutorId: InterlocutorId("moderator"),
        reads: @[SlotId("worker_reports")],
        writes: @[SlotId("final_decision")],
        config: %*{"promptTemplate": "Synthesize reports: {{slot:worker_reports}}", "outputSlot": "final_decision"}
      ),
      NodeDef(id: NodeId("end"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("supervisor_plan"), kind: mkControl, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("supervisor_plan"), toNode: NodeId("worker_arch"), kind: mkControl, channelId: ChannelId("ch_bcast")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("supervisor_plan"), toNode: NodeId("worker_dev"), kind: mkControl, channelId: ChannelId("ch_bcast")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("worker_arch"), toNode: NodeId("barrier"), kind: mkData, channelId: ChannelId("ch_barrier")),
      EdgeDef(id: EdgeId("e5"), fromNode: NodeId("worker_dev"), toNode: NodeId("barrier"), kind: mkData, channelId: ChannelId("ch_barrier")),
      EdgeDef(id: EdgeId("e6"), fromNode: NodeId("barrier"), toNode: NodeId("supervisor_synth"), kind: mkData, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e7"), fromNode: NodeId("supervisor_synth"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_direct"))
    ],
    meta: %*{"motif": "supervisor"}
  )
  result = attachMotifContracts(result, "supervisor")

proc buildConcurrentPanelMotif*(prompt: string = "", maxSteps: int = 24): GraphDef =
  ## Construit le motif concurrentPanel avec interlocuteurs distincts réunis sur csBarrier (SPEC 10.7).
  let stepsBound = if maxSteps > 0: maxSteps else: 24
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_concurrent_panel",
    name: "ConcurrentPanel Motif",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
      SlotDecl(id: SlotId("panel_arch"), slotType: stString),
      SlotDecl(id: SlotId("panel_rev"), slotType: stString),
      SlotDecl(id: SlotId("panel_sql"), slotType: stString),
      SlotDecl(id: SlotId("panel_merged"), slotType: stString)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_bcast"), semantics: csBroadcast),
      ChannelDef(id: ChannelId("ch_barrier"), semantics: csBarrier),
      ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(
        id: NodeId("panel_arch"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "architect",
        interlocutorId: InterlocutorId("architect"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("panel_arch")],
        config: %*{"promptTemplate": "Panel arch: {{prompt}}", "outputSlot": "panel_arch"}
      ),
      NodeDef(
        id: NodeId("panel_rev"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "reviewer",
        interlocutorId: InterlocutorId("reviewer"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("panel_rev")],
        config: %*{"promptTemplate": "Panel rev: {{prompt}}", "outputSlot": "panel_rev"}
      ),
      NodeDef(
        id: NodeId("panel_sql"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "sql_auditor",
        interlocutorId: InterlocutorId("sql_auditor"),
        reads: @[SlotId("prompt")],
        writes: @[SlotId("panel_sql")],
        config: %*{"promptTemplate": "Panel sql: {{prompt}}", "outputSlot": "panel_sql"}
      ),
      NodeDef(
        id: NodeId("panel_merge"),
        category: ncMerge,
        factoryId: FactoryMerge,
        reads: @[SlotId("panel_arch"), SlotId("panel_rev"), SlotId("panel_sql")],
        writes: @[SlotId("panel_merged")],
        config: %*{"outputSlot": "panel_merged", "mergeMode": "object"}
      ),
      NodeDef(id: NodeId("end"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("panel_arch"), kind: mkControl, channelId: ChannelId("ch_bcast")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("start"), toNode: NodeId("panel_rev"), kind: mkControl, channelId: ChannelId("ch_bcast")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("start"), toNode: NodeId("panel_sql"), kind: mkControl, channelId: ChannelId("ch_bcast")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("panel_arch"), toNode: NodeId("panel_merge"), kind: mkData, channelId: ChannelId("ch_barrier")),
      EdgeDef(id: EdgeId("e5"), fromNode: NodeId("panel_rev"), toNode: NodeId("panel_merge"), kind: mkData, channelId: ChannelId("ch_barrier")),
      EdgeDef(id: EdgeId("e6"), fromNode: NodeId("panel_sql"), toNode: NodeId("panel_merge"), kind: mkData, channelId: ChannelId("ch_barrier")),
      EdgeDef(id: EdgeId("e7"), fromNode: NodeId("panel_merge"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_direct"))
    ],
    meta: %*{"motif": "concurrentPanel"}
  )
  result = attachMotifContracts(result, "concurrentPanel")

proc buildDebateMotif*(prompt: string = "", rounds: int = 2, maxSteps: int = 32): GraphDef =
  ## Construit le motif debate multi-tours avec barrière csBarrier réinitialisée par tour (R31, SPEC 10.8).
  let stepsBound = if maxSteps > 0: maxSteps else: 32
  let roundsBound = if rounds > 0: rounds else: 2
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "motif_debate",
    name: "Multi-Round Debate Motif",
    entryNode: NodeId("start"),
    maxSteps: stepsBound,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %prompt),
      SlotDecl(id: SlotId("arch_out"), slotType: stString),
      SlotDecl(id: SlotId("rev_out"), slotType: stString),
      SlotDecl(id: SlotId("round_transcript"), slotType: stString, defaultValue: %""),
      SlotDecl(id: SlotId("round"), slotType: stInt, defaultValue: %0),
      SlotDecl(id: SlotId("debate_done"), slotType: stBool, defaultValue: %false),
      SlotDecl(id: SlotId("consensus"), slotType: stString)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_bcast_start"), semantics: csBroadcast),
      ChannelDef(id: ChannelId("ch_bcast_round"), semantics: csBroadcast),
      ChannelDef(id: ChannelId("ch_barrier_debate"), semantics: csBarrier),
      ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(
        id: NodeId("debater_arch"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "architect",
        interlocutorId: InterlocutorId("architect"),
        reads: @[SlotId("prompt"), SlotId("round_transcript"), SlotId("round")],
        writes: @[SlotId("arch_out")],
        config: %*{
          "promptTemplate": "Architect round {{slot:round}} on {{prompt}} (prior: {{slot:round_transcript}})",
          "outputSlot": "arch_out"
        }
      ),
      NodeDef(
        id: NodeId("debater_rev"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "reviewer",
        interlocutorId: InterlocutorId("reviewer"),
        reads: @[SlotId("prompt"), SlotId("round_transcript"), SlotId("round")],
        writes: @[SlotId("rev_out")],
        config: %*{
          "promptTemplate": "Reviewer round {{slot:round}} on {{prompt}} (prior: {{slot:round_transcript}})",
          "outputSlot": "rev_out"
        }
      ),
      NodeDef(
        id: NodeId("round_merge"),
        category: ncMerge,
        factoryId: FactoryMerge,
        reads: @[SlotId("arch_out"), SlotId("rev_out"), SlotId("round")],
        writes: @[SlotId("round_transcript"), SlotId("round"), SlotId("debate_done")],
        config: %*{
          "outputSlot": "round_transcript",
          "mergeMode": "object",
          "iterationSlot": "round",
          "approvedSlot": "debate_done",
          "maxIterations": roundsBound,
          "approveOnIteration": roundsBound
        }
      ),
      NodeDef(
        id: NodeId("debate_gate"),
        category: ncRouter,
        factoryId: FactoryRouter,
        reads: @[SlotId("debate_done")],
        config: %*{
          "routes": [
            {"whenSlot": "debate_done", "equals": true, "target": "moderator_close"},
            {"whenSlot": "debate_done", "equals": false, "target": "round_bcast"}
          ]
        }
      ),
      NodeDef(
        id: NodeId("round_bcast"),
        category: ncMerge,
        factoryId: FactoryMerge,
        config: %*{"mergeMode": "passthrough"}
      ),
      NodeDef(
        id: NodeId("moderator_close"),
        category: ncLlm,
        factoryId: FactoryLlm,
        roleId: "moderator",
        interlocutorId: InterlocutorId("moderator"),
        reads: @[SlotId("round_transcript")],
        writes: @[SlotId("consensus")],
        config: %*{
          "promptTemplate": "Final consensus from: {{slot:round_transcript}}",
          "outputSlot": "consensus"
        }
      ),
      NodeDef(id: NodeId("end"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("debater_arch"), kind: mkControl, channelId: ChannelId("ch_bcast_start")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("start"), toNode: NodeId("debater_rev"), kind: mkControl, channelId: ChannelId("ch_bcast_start")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("debater_arch"), toNode: NodeId("round_merge"), kind: mkData, channelId: ChannelId("ch_barrier_debate")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("debater_rev"), toNode: NodeId("round_merge"), kind: mkData, channelId: ChannelId("ch_barrier_debate")),
      EdgeDef(id: EdgeId("e5"), fromNode: NodeId("round_merge"), toNode: NodeId("debate_gate"), kind: mkData, channelId: ChannelId("ch_direct")),
      EdgeDef(id: EdgeId("e6"), fromNode: NodeId("debate_gate"), toNode: NodeId("round_bcast"), kind: mkControl, channelId: ChannelId("ch_direct"), slotId: some(SlotId("debate_done")), meta: %*{"loopBack": true}),
      EdgeDef(id: EdgeId("e7"), fromNode: NodeId("debate_gate"), toNode: NodeId("moderator_close"), kind: mkData, channelId: ChannelId("ch_direct"), slotId: some(SlotId("debate_done"))),
      EdgeDef(id: EdgeId("e8"), fromNode: NodeId("round_bcast"), toNode: NodeId("debater_arch"), kind: mkControl, channelId: ChannelId("ch_bcast_round")),
      EdgeDef(id: EdgeId("e9"), fromNode: NodeId("round_bcast"), toNode: NodeId("debater_rev"), kind: mkControl, channelId: ChannelId("ch_bcast_round")),
      EdgeDef(id: EdgeId("e10"), fromNode: NodeId("moderator_close"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_direct"))
    ],
    meta: %*{"motif": "debate"}
  )
  result = attachMotifContracts(result, "debate")

proc buildMotif*(kind: MotifKind, prompt: string = "", maxSteps: int = 0): GraphDef =
  ## Construit le GraphDef validable d'un motif donné par MotifKind (SPEC 10).
  case kind
  of mkSequential:
    result = buildSequentialMotif(prompt, maxSteps)
  of mkRouter:
    result = buildRouterMotif(prompt, maxSteps = maxSteps)
  of mkFanOutFanIn:
    result = buildFanOutFanInMotif(prompt, maxSteps)
  of mkCritiqueLoop:
    result = buildCritiqueLoopMotif(prompt, maxSteps = maxSteps)
  of mkToolLoop:
    result = buildToolLoopMotif(prompt, maxSteps = maxSteps)
  of mkSupervisor:
    result = buildSupervisorMotif(prompt, maxSteps)
  of mkConcurrentPanel:
    result = buildConcurrentPanelMotif(prompt, maxSteps)
  of mkDebate:
    result = buildDebateMotif(prompt, maxSteps = maxSteps)

proc buildMotif*(name: string, prompt: string = "", maxSteps: int = 0): MotifBuildResult =
  ## Construit un GraphDef de motif par son nom canonique en échouant en mode fermé si inconnu (D6, SPEC 10).
  let kindOpt = parseMotifKind(name)
  if kindOpt.isNone:
    result = MotifBuildResult(
      ok: false,
      graph: GraphDef(),
      error: some(makeError(ekValidation, "errUnknownMotif", "Unknown motif name '" & name & "'"))
    )
    return
  result = MotifBuildResult(
    ok: true,
    graph: buildMotif(kindOpt.get(), prompt, maxSteps),
    error: none(RuntimeError)
  )
