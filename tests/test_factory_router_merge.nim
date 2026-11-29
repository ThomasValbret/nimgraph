## Suite de tests dédiée pour les fabriques ncRouter et ncMerge (C11.2, C1.3, C7, C10, R12).
import std/[unittest, json, options]
import core/[ids, types, delta, state, payload_schema, condition]
import roles/router_factory

proc mkRmState(): State =
  let res = newState(@[
    SlotDecl(id: SlotId("score"), slotType: stInt, defaultValue: %85),
    SlotDecl(id: SlotId("a"), slotType: stString, defaultValue: %"val_a"),
    SlotDecl(id: SlotId("b"), slotType: stString, defaultValue: %"val_b"),
    SlotDecl(id: SlotId("merged"), slotType: stJsonObject),
    SlotDecl(id: SlotId("merged_str"), slotType: stString)
  ])
  doAssert res.err.isNone
  result = res.state

proc mkEnv(id, fn, tn, ch: string, k: MessageKind, p: JsonNode): Envelope =
  result = Envelope(
    schemaVersion: CurrentSchemaVersion, id: id, kind: k,
    channelId: ChannelId(ch), fromNode: NodeId(fn), toNode: some(NodeId(tn)),
    step: 1, payload: p, meta: newJNull()
  )

suite "Factory Router & Merge (C11.2)":
  test "ncRouter predicates, EdgeCondition AST fallback, and closed error paths":
    let st = mkRmState()
    let condRes = parseEdgeConditionJson(%*{"kind": "compare", "slotId": "score", "op": ">=", "value": 80})
    check(condRes.ok)
    let edges = @[
      EdgeDef(id: EdgeId("e_hi"), fromNode: NodeId("r"), toNode: NodeId("hi"),
        kind: mkData, channelId: ChannelId("ch"), condition: some(condRes.cond)),
      EdgeDef(id: EdgeId("e_lo"), fromNode: NodeId("r"), toNode: NodeId("lo"),
        kind: mkData, channelId: ChannelId("ch"))
    ]
    let runner = makeRouterRunner(edges)

    # AST EdgeCondition fallback when routes is absent
    let astOut = runner.run(NodeContext(
      runId: RunId("rrm1"), step: 1,
      node: NodeDef(id: NodeId("r"), category: ncRouter),
      stateSnapshot: st
    ))
    check(astOut.err.isNone and astOut.outbound.len == 1 and astOut.outbound[0].toNode == some(NodeId("hi")))

    # whenPayloadField & whenInboxKind routing
    let ruleOut = runner.run(NodeContext(
      runId: RunId("rrm1"), step: 1,
      node: NodeDef(id: NodeId("r"), category: ncRouter, config: %*{
        "routes": [
          {"target": "lo", "whenInboxKind": "data", "whenPayloadField": "tag", "equals": "low"},
          {"target": "hi", "whenSlot": "score", "gte": 80}
        ]
      }),
      stateSnapshot: st,
      inbox: @[mkEnv("i1", "src", "r", "ch", mkData, %*{"tag": "low"})]
    ))
    check(ruleOut.err.isNone and ruleOut.outbound[0].toNode == some(NodeId("lo")))

    # Undeclared target & no matching route fail closed
    let undecl = runner.run(NodeContext(
      runId: RunId("rrm1"), step: 1,
      node: NodeDef(id: NodeId("r"), category: ncRouter, config: %*{
        "routes": [{"target": "ghost", "whenSlot": "score", "gte": 80}]
      }),
      stateSnapshot: st
    ))
    check(undecl.err.isSome and undecl.err.get().code == "errUndeclaredRouteTarget")

    let noMatch = runner.run(NodeContext(
      runId: RunId("rrm1"), step: 1,
      node: NodeDef(id: NodeId("r"), category: ncRouter, config: %*{
        "routes": [{"target": "lo", "whenSlot": "score", "lt": 10}]
      }),
      stateSnapshot: st
    ))
    check(noMatch.err.isSome and noMatch.err.get().code == "errNoMatchingRoute")

  test "ncMerge inbox contract validation and JoinPolicy semantics (C1.3, C7)":
    let st = mkRmState()
    let pcRes = payloadContractFromJson(%*{"type": "object", "required": {"ok": {"type": "bool"}}})
    check(pcRes.ok)
    let edges = @[
      EdgeDef(id: EdgeId("in1"), fromNode: NodeId("b1"), toNode: NodeId("m"),
        kind: mkData, channelId: ChannelId("ch"), payloadContract: some(pcRes.contract)),
      EdgeDef(id: EdgeId("in2"), fromNode: NodeId("b2"), toNode: NodeId("m"),
        kind: mkData, channelId: ChannelId("ch")),
      EdgeDef(id: EdgeId("out"), fromNode: NodeId("m"), toNode: NodeId("end"),
        kind: mkData, channelId: ChannelId("ch"))
    ]
    let runner = makeMergeRunner(edges)

    let badIn = runner.run(NodeContext(
      runId: RunId("rrm2"), step: 1,
      node: NodeDef(id: NodeId("m"), category: ncMerge, config: %*{"outputSlot": "merged"}),
      stateSnapshot: st,
      inbox: @[mkEnv("m1", "b1", "m", "ch", mkData, %*{"ok": "bad"})]
    ))
    check(badIn.err.isSome and badIn.err.get().code == "errPayloadContract")

    # jpFirstSuccess ignores mkError when an ok envelope arrives and writes object output
    let firstOk = runner.run(NodeContext(
      runId: RunId("rrm2"), step: 1,
      node: NodeDef(id: NodeId("m"), category: ncMerge,
        config: %*{"joinPolicy": "first_success", "outputSlot": "merged", "mergeMode": "object"}),
      stateSnapshot: st,
      inbox: @[
        mkEnv("m1", "b1", "m", "ch", mkError, %*{"code": "errNode", "message": "branch1 failed"}),
        mkEnv("m2", "b2", "m", "ch", mkData, %*{"ok": true})
      ]
    ))
    check(firstOk.err.isNone and firstOk.deltas.len == 1 and firstOk.outbound.len == 1)

    # jpQuorum unreachable fails closed
    let qFail = runner.run(NodeContext(
      runId: RunId("rrm2"), step: 1,
      node: NodeDef(id: NodeId("m"), category: ncMerge,
        config: %*{"joinPolicy": "quorum", "quorum": 2, "outputSlot": "merged_str"}),
      stateSnapshot: st,
      inbox: @[mkEnv("m2", "b2", "m", "ch", mkData, %*{"ok": true})]
    ))
    check(qFail.err.isSome and qFail.err.get().code == "errJoinQuorumUnreachable")
