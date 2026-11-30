## Fabriques des motifs multi-interlocuteurs (supervisor, panel, débat) (SPEC 10.6–10.8, C11.3, SI-21).
import std/[json, options]
import ../core/[ids, types]
import ../roles/factories
import ./contracts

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

