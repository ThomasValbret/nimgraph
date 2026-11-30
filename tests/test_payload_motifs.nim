## Tests C1 : rejeu des 8 motifs et rejet des 4 violations de contrat sur chemin d'erreur (AC1.1).
import std/[unittest, json, options, os]
import core/[ids, types, graph, validate, runtime, payload]
import channels/channels
import roles/factories
import motifs/motifs
import payload_test_support

suite "Semantic Payload Contracts across All 8 Motifs (AC1.1)":
  test "AC1.1: all 8 motifs pass in replay mode and reject type/missing/enum/bound violations via error path":
    let ws = makeTempWs("motifs")
    defer: removeDir(ws)
    let deps = makeOfflineDeps(ws)
    let violations = @[
      ("type", %*{
        "content": 123, "finishReason": "stop", "model": "mock-model",
        "roleId": "architect", "slot": "s", "toolCalls": []
      }),
      ("missing_key", %*{
        "finishReason": "stop", "model": "mock-model",
        "roleId": "architect", "slot": "s", "toolCalls": []
      }),
      ("enum", %*{
        "content": "ok", "finishReason": "invalid_reason", "model": "mock-model",
        "roleId": "architect", "slot": "s", "toolCalls": []
      }),
      ("bound", %*{
        "content": "ok", "finishReason": "stop", "model": "mock-model",
        "roleId": "architect", "slot": "s", "toolCalls": [], "round": -5
      })
    ]

    for info in listMotifs():
      let g = buildMotif(info.kind, "contract audit")
      check(validateGraph(g).ok)
      # Replay pass
      var repDeps = deps
      repDeps.llmClient = buildReplayClientFromMotif(g, deps)
      let repRun = runGraph(g, buildNodeRegistry(repDeps, g), RunConfig(
        runId: RunId("rep-" & info.name),
        channelRouter: some(newChannelRouter())
      ))
      check(repRun.status == rsCompleted)
      check(replayTrace(repRun.trace, g.slots).ok)

      # Identify an LLM producer node & outgoing non-error edge in this motif
      var targetNode = NodeId("")
      var targetEdge = EdgeDef()
      for n in g.nodes:
        if n.category == ncLlm:
          for e in g.outgoingEdges(n.id):
            if e.kind != mkError and not e.isErrorEdge and e.payloadContract.isSome:
              targetNode = n.id
              targetEdge = e
              break
          if not targetNode.isEmpty():
            break
      check(not targetNode.isEmpty())

      # Test all 4 violation kinds on the motif's actual edge PayloadContract
      for (vLabel, badPayload) in violations:
        var vg = g
        let chId = vg.channels[0].id
        vg.nodes.add(NodeDef(id: NodeId("c_err_end"), category: ncEnd))
        vg.edges.add(EdgeDef(
          id: EdgeId("e_c_err"), fromNode: targetNode, toNode: NodeId("c_err_end"),
          kind: mkError, channelId: chId, isErrorEdge: true
        ))
        # Clear node-level contract on targetNode so the outgoing edge admission path (C1.2) is exercised directly
        for i in 0 ..< vg.nodes.len:
          if vg.nodes[i].id == targetNode:
            vg.nodes[i].payloadContract = none(PayloadContract)
            vg.nodes[i].factoryId = "badContractInjector"
        var vReg = buildNodeRegistry(deps, vg)
        vReg.add(("badContractInjector", makeBadContractInjector(targetEdge, vLabel, $badPayload)))
        let vRes = runGraph(vg, vReg, RunConfig(channelRouter: some(newChannelRouter())))
        check(vRes.status == rsCompleted)
        var foundContractErr = false
        for rec in vRes.trace.records:
          if rec.kind == teError and rec.details["code"].getStr() == "errPayloadContract":
            if rec.details["meta"]["envelope"]["id"].getStr() == "bad-" & vLabel:
              foundContractErr = true
        check(foundContractErr)
