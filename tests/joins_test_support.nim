## Aides partagées des suites tests/test_joins_*.nim (C7, C11.3).
import std/[json, options]
import ../src/core/[ids, types]

proc mkNode*(id: string, cat: NodeCategory, cfg: JsonNode = nil): NodeDef =
  ## Construit un NodeDef de test pour les graphes de jointure.
  result = NodeDef(id: NodeId(id), category: cat, factoryId: (if cat in {ncStart, ncEnd}: "" else: "f"), config: cfg)

proc mkEdge*(id, fn, tn: string, kind: MessageKind, ch: string): EdgeDef =
  ## Construit un EdgeDef de test.
  result = EdgeDef(id: EdgeId(id), fromNode: NodeId(fn), toNode: NodeId(tn),
    kind: kind, channelId: ChannelId(ch), isErrorEdge: (kind == mkError))

proc mkEnv*(id, fn, ch: string, kind: MessageKind = mkData, step: int = 1, toN: string = ""): Envelope =
  ## Construit une enveloppe de test pour les canaux et jointures.
  result = Envelope(
    schemaVersion: CurrentSchemaVersion,
    id: id,
    kind: kind,
    channelId: ChannelId(ch),
    fromNode: NodeId(fn),
    toNode: (if toN.len > 0: some(NodeId(toN)) else: none(NodeId)),
    step: step,
    payload: (if kind == mkError: %*{"code": "errTool", "message": "boom"} else: %*{"from": fn})
  )

proc makeDiamondGraph*(policyCfg: JsonNode, qWaitMs: int = 0, slowHops: bool = true): GraphDef =
  ## Construit un graphe diamant multi-branches avec nœud de fusion configuré.
  var nodes = @[
    mkNode("start", ncStart),
    mkNode("fast_1", ncLlm),
    mkNode("merge_node", ncMerge, policyCfg),
    mkNode("end", ncEnd)
  ]
  var edges = @[
    mkEdge("e_s_f1", "start", "fast_1", mkControl, "ch_bc"),
    mkEdge("e_f1_m", "fast_1", "merge_node", mkData, "ch_bar"),
    mkEdge("e_m_e", "merge_node", "end", mkControl, "ch_dir")
  ]
  if slowHops:
    for idx in [2, 3, 4]:
      let a = "slow_" & $idx & "a"
      let b = "slow_" & $idx & "b"
      let c = "slow_" & $idx & "c"
      nodes.add(mkNode(a, ncTool)); nodes.add(mkNode(b, ncTool)); nodes.add(mkNode(c, ncLlm))
      edges.add(mkEdge("e_s_" & $idx, "start", a, mkControl, "ch_bc"))
      edges.add(mkEdge("e_" & $idx & "ab", a, b, mkControl, "ch_dir"))
      edges.add(mkEdge("e_" & $idx & "bc", b, c, mkControl, "ch_dir"))
      edges.add(mkEdge("e_" & $idx & "m", c, "merge_node", mkData, "ch_bar"))
  else:
    for idx in [2, 3, 4]:
      let b = "b" & $idx
      nodes.add(mkNode(b, ncLlm))
      edges.add(mkEdge("e_s_" & $idx, "start", b, mkControl, "ch_bc"))
      edges.add(mkEdge("e_" & $idx & "m", b, "merge_node", mkData, "ch_bar"))
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "g_diamond",
    entryNode: NodeId("start"),
    maxSteps: 16,
    channels: @[
      ChannelDef(id: ChannelId("ch_bc"), semantics: csBroadcast),
      ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect),
      ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier),
      ChannelDef(id: ChannelId("ch_q"), semantics: csQueue, capacity: 1, queueWaitMs: qWaitMs)
    ],
    nodes: nodes,
    edges: edges
  )
