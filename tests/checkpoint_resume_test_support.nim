## Aides partagées des suites tests/test_checkpoint_*.nim (C4, C11.3).
import std/json
import core/[ids, types]

proc makeResumeTestGraph*(maxSteps: int = 12): GraphDef =
  ## Construit un graphe de test multi-canaux pour la reprise C4.
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "g_c4_unit",
    name: "C4 Unit Graph",
    entryNode: NodeId("start"),
    maxSteps: maxSteps,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, required: true, defaultValue: %"go"),
      SlotDecl(id: SlotId("slot_a"), slotType: stAny, required: false),
      SlotDecl(id: SlotId("slot_b"), slotType: stInt, required: false)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect, capacity: 8),
      ChannelDef(id: ChannelId("ch_q"), semantics: csQueue, capacity: 8),
      ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier, capacity: 8)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(id: NodeId("step_a"), category: ncLlm, factoryId: "llm"),
      NodeDef(id: NodeId("step_b"), category: ncLlm, factoryId: "llm"),
      NodeDef(id: NodeId("merge"), category: ncMerge, factoryId: "merge"),
      NodeDef(id: NodeId("finish"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("step_a"),
        kind: mkControl, channelId: ChannelId("ch_dir")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("step_a"), toNode: NodeId("step_b"),
        kind: mkData, channelId: ChannelId("ch_q")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("step_b"), toNode: NodeId("merge"),
        kind: mkData, channelId: ChannelId("ch_bar")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("merge"), toNode: NodeId("finish"),
        kind: mkControl, channelId: ChannelId("ch_dir"))
    ],
    meta: newJNull()
  )
