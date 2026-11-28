## Suite de tests des sémantiques de canal et admission R7-R10 (T7, SPEC 5.6).
import std/[unittest, json, options, strutils]
import core/[ids, types, runtime]
import channels/channels

proc makeTestGraph(): GraphDef =
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "chan_test",
    entryNode: NodeId("start"),
    maxSteps: 10,
    channels: @[
      ChannelDef(id: ChannelId("directCh"), semantics: csDirect, capacity: 0),
      ChannelDef(id: ChannelId("bcastCh"), semantics: csBroadcast, capacity: 0),
      ChannelDef(id: ChannelId("queueCh"), semantics: csQueue, capacity: 2),
      ChannelDef(id: ChannelId("latestCh"), semantics: csLatest, capacity: 0),
      ChannelDef(id: ChannelId("barrierCh"), semantics: csBarrier, capacity: 0)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(id: NodeId("p1"), category: ncLlm, factoryId: "p"),
      NodeDef(id: NodeId("p2"), category: ncLlm, factoryId: "p"),
      NodeDef(id: NodeId("sinkA"), category: ncMerge, factoryId: "s"),
      NodeDef(id: NodeId("sinkB"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("ed1"), fromNode: NodeId("p1"), toNode: NodeId("sinkA"), kind: mkData, channelId: ChannelId("directCh")),
      EdgeDef(id: EdgeId("ed2"), fromNode: NodeId("p1"), toNode: NodeId("sinkB"), kind: mkData, channelId: ChannelId("directCh")),
      EdgeDef(id: EdgeId("eb1"), fromNode: NodeId("start"), toNode: NodeId("p1"), kind: mkControl, channelId: ChannelId("bcastCh")),
      EdgeDef(id: EdgeId("eb2"), fromNode: NodeId("start"), toNode: NodeId("p2"), kind: mkControl, channelId: ChannelId("bcastCh")),
      EdgeDef(id: EdgeId("eq1"), fromNode: NodeId("p1"), toNode: NodeId("sinkA"), kind: mkData, channelId: ChannelId("queueCh")),
      EdgeDef(id: EdgeId("el1"), fromNode: NodeId("p1"), toNode: NodeId("sinkA"), kind: mkData, channelId: ChannelId("latestCh")),
      EdgeDef(id: EdgeId("ebar2"), fromNode: NodeId("p2"), toNode: NodeId("sinkA"), kind: mkData, channelId: ChannelId("barrierCh")),
      EdgeDef(id: EdgeId("ebar1"), fromNode: NodeId("p1"), toNode: NodeId("sinkA"), kind: mkData, channelId: ChannelId("barrierCh"))
    ]
  )

suite "Channels (T7, R7-R10, SPEC 5.6)":
  test "T1: channels module obeys R2/D7 without forbidden imports":
    const chSrc = staticRead("../src/channels/channels.nim")
    for pat in ["of RootObj", "of CatchableError", "of Exception"]:
      check(not chSrc.contains(pat))
    for line in chSrc.splitLines():
      let trimmed = line.strip()
      if trimmed.startsWith("import ") or trimmed.startsWith("from "):
        for modName in ["os", "times", "random", "httpclient", "envvars",
                        "threadpool", "llm", "tools", "store", "roles", "motifs", "cli"]:
          check(not trimmed.contains("/" & modName))
          check(not trimmed.contains(" " & modName))

  test "R7-R9: envelope admission rejects malformed, mkInfo, and invalid schemaVersion":
    let g = makeTestGraph()
    var router = newChannelRouter()
    check(router.init(g).isNone)

    # R7: empty id
    check(not router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "", kind: mkData,
      channelId: ChannelId("queueCh"), fromNode: NodeId("p1"), payload: %*{}
    )).ok)

    # R7: unknown channel
    check(not router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "m1", kind: mkData,
      channelId: ChannelId("unknown"), fromNode: NodeId("p1"), payload: %*{}
    )).ok)

    # R8 / SPEC 5.4: mkInfo rejected
    let infoRes = router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "m2", kind: mkInfo,
      channelId: ChannelId("queueCh"), fromNode: NodeId("p1"), payload: %*{}
    ))
    check(not infoRes.ok)
    check(infoRes.error.get().code == "errInfoEnvelopeForbidden")

    # R8: undeclared edge
    check(not router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "m3", kind: mkData,
      channelId: ChannelId("queueCh"), fromNode: NodeId("p2"), payload: %*{}
    )).ok)

    # R9: bad envelope schemaVersion and bad payload schemaVersion
    check(not router.admit(Envelope(
      schemaVersion: "2.0", id: "m4", kind: mkData,
      channelId: ChannelId("queueCh"), fromNode: NodeId("p1"), payload: %*{}
    )).ok)
    check(not router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "m5", kind: mkData,
      channelId: ChannelId("queueCh"), fromNode: NodeId("p1"),
      payload: %*{"schemaVersion": "9.0"}
    )).ok)

  test "R10 & SPEC 5.6: csDirect, csBroadcast, csQueue, csLatest, csBarrier and snapshot":
    let g = makeTestGraph()
    var router = newChannelRouter()
    check(router.init(g).isNone)

    # csDirect: ambiguous target fails closed; explicit toNode succeeds
    let ambig = router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "d1", kind: mkData,
      channelId: ChannelId("directCh"), fromNode: NodeId("p1"), payload: %*{"v": 1}
    ))
    check(not ambig.ok)
    check(ambig.error.get().code == "errAmbiguousDirectTarget")
    check(router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "d2", kind: mkData,
      channelId: ChannelId("directCh"), fromNode: NodeId("p1"), toNode: some(NodeId("sinkA")),
      payload: %*{"v": 1}
    )).ok)
    let dOut = router.deliver(0)
    check(dOut.deliveries.len == 1 and dOut.deliveries[0].nodeId == NodeId("sinkA"))

    # csBroadcast: clones payload independently per subscriber and enforces per-subscriber capacity
    check(router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "b1", kind: mkControl,
      channelId: ChannelId("bcastCh"), fromNode: NodeId("start"), payload: %*{"x": 1}
    )).ok)
    var bOut = router.deliver(1)
    check(bOut.deliveries.len == 2)
    bOut.deliveries[0].envelopes[0].payload["x"] = %99
    check(bOut.deliveries[1].envelopes[0].payload["x"].getInt() == 1)

    var capBcastGraph = g
    capBcastGraph.channels[1].capacity = 1
    var capRouter = newChannelRouter()
    check(capRouter.init(capBcastGraph).isNone)
    # 2 subscribers on capacity=1: 1st broadcast succeeds (1 per subscriber), 2nd fails closed
    check(capRouter.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "bc-cap-1", kind: mkControl,
      channelId: ChannelId("bcastCh"), fromNode: NodeId("start"), payload: %*{"n": 1}
    )).ok)
    let bcCapFull = capRouter.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "bc-cap-2", kind: mkControl,
      channelId: ChannelId("bcastCh"), fromNode: NodeId("start"), payload: %*{"n": 2}
    ))
    check(not bcCapFull.ok)
    check(bcCapFull.error.get().code == "errChannelFull")
    check(capRouter.deliver(0).deliveries.len == 2)

    # csQueue: FIFO + capacity=2 limit
    check(router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "q1", kind: mkData,
      channelId: ChannelId("queueCh"), fromNode: NodeId("p1"), payload: %*{"seq": 1}
    )).ok)
    check(router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "q2", kind: mkData,
      channelId: ChannelId("queueCh"), fromNode: NodeId("p1"), payload: %*{"seq": 2}
    )).ok)
    let qFull = router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "q3", kind: mkData,
      channelId: ChannelId("queueCh"), fromNode: NodeId("p1"), payload: %*{"seq": 3}
    ))
    check(not qFull.ok)
    check(qFull.error.get().code == "errChannelFull")
    let qOut = router.deliver(2)
    check(qOut.deliveries[0].envelopes.len == 2)
    check(qOut.deliveries[0].envelopes[0].payload["seq"].getInt() == 1)
    check(qOut.deliveries[0].envelopes[1].payload["seq"].getInt() == 2)

    # csLatest: overwrites unread older value
    check(router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "l1", kind: mkData,
      channelId: ChannelId("latestCh"), fromNode: NodeId("p1"), payload: %*{"v": "old"}
    )).ok)
    check(router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "l2", kind: mkData,
      channelId: ChannelId("latestCh"), fromNode: NodeId("p1"), payload: %*{"v": "new"}
    )).ok)
    let lOut = router.deliver(3)
    check(lOut.deliveries.len == 1 and lOut.deliveries[0].envelopes.len == 1)
    check(lOut.deliveries[0].envelopes[0].payload["v"].getStr() == "new")
    check(router.deliver(4).deliveries.len == 0)

    # csBarrier: waits for all producers, rejects duplicate, snapshots/restores, releases sorted
    check(router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "bar-p2", kind: mkData,
      channelId: ChannelId("barrierCh"), fromNode: NodeId("p2"), payload: %*{"who": "p2"}
    )).ok)
    check(router.hasPending())
    check(router.deliver(5).deliveries.len == 0) # incomplete barrier

    let dupRes = router.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "bar-p2-dup", kind: mkData,
      channelId: ChannelId("barrierCh"), fromNode: NodeId("p2"), payload: %*{"who": "p2"}
    ))
    check(not dupRes.ok)
    check(dupRes.error.get().code == "errBarrierDuplicateProducer")

    # Snapshot and restore mid-barrier
    let snap = router.snapshot()
    check(snap["schemaVersion"].getStr() == CurrentSchemaVersion)
    var router2 = newChannelRouter()
    check(router2.init(g).isNone)
    check(router2.restore(snap).isNone)
    check(router2.restore(%*{"schemaVersion": "bad"}).isSome)
    # Regression: missing/malformed bucket keys fail closed without KeyError and preserve state
    check(router2.restore(%*{
      "schemaVersion": "1.0",
      "buckets": [{"channelId": "queueCh"}]
    }).isSome)
    check(router2.restore(%*{
      "schemaVersion": "1.0",
      "buckets": [{"channelId": "queueCh", "queue": "bad", "latestItems": [], "barrierReceived": []}]
    }).isSome)
    check(router2.hasPending())

    check(router2.admit(Envelope(
      schemaVersion: CurrentSchemaVersion, id: "bar-p1", kind: mkData,
      channelId: ChannelId("barrierCh"), fromNode: NodeId("p1"), payload: %*{"who": "p1"}
    )).ok)
    let barOut = router2.deliver(6)
    check(barOut.deliveries.len == 1 and barOut.deliveries[0].envelopes.len == 2)
    check(barOut.deliveries[0].envelopes[0].fromNode == NodeId("p1"))
    check(barOut.deliveries[0].envelopes[1].fromNode == NodeId("p2"))
    check(not router2.hasPending())

  test "Runtime integration with csBroadcast -> concurrent branches -> csBarrier":
    let fanGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "fan_barrier",
      entryNode: NodeId("start"),
      maxSteps: 8,
      slots: @[SlotDecl(id: SlotId("summary"), slotType: stString)],
      channels: @[
        ChannelDef(id: ChannelId("fan"), semantics: csBroadcast),
        ChannelDef(id: ChannelId("join"), semantics: csBarrier),
        ChannelDef(id: ChannelId("done"), semantics: csDirect)
      ],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(id: NodeId("w2"), category: ncLlm, factoryId: "w"),
        NodeDef(id: NodeId("w1"), category: ncLlm, factoryId: "w"),
        NodeDef(id: NodeId("merge"), category: ncMerge, factoryId: "m"),
        NodeDef(id: NodeId("endNode"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("f1"), fromNode: NodeId("start"), toNode: NodeId("w1"), kind: mkControl, channelId: ChannelId("fan")),
        EdgeDef(id: EdgeId("f2"), fromNode: NodeId("start"), toNode: NodeId("w2"), kind: mkControl, channelId: ChannelId("fan")),
        EdgeDef(id: EdgeId("j2"), fromNode: NodeId("w2"), toNode: NodeId("merge"), kind: mkData, channelId: ChannelId("join")),
        EdgeDef(id: EdgeId("j1"), fromNode: NodeId("w1"), toNode: NodeId("merge"), kind: mkData, channelId: ChannelId("join")),
        EdgeDef(id: EdgeId("d1"), fromNode: NodeId("merge"), toNode: NodeId("endNode"), kind: mkControl, channelId: ChannelId("done"))
      ]
    )
    let reg: NodeRegistry = @[
      ("w", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        result = NodeOutcome(outbound: @[
          Envelope(schemaVersion: CurrentSchemaVersion, id: "out-" & $ctx.node.id,
            kind: mkData, channelId: ChannelId("join"), fromNode: ctx.node.id,
            toNode: some(NodeId("merge")), payload: %*{"w": $ctx.node.id})
        ])
      )),
      ("m", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        check(ctx.inbox.len == 2)
        let txt = ctx.inbox[0].payload["w"].getStr() & "+" & ctx.inbox[1].payload["w"].getStr()
        result = NodeOutcome(
          deltas: @[Delta(slotId: SlotId("summary"), op: doSet, value: %txt)],
          outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "fin",
            kind: mkControl, channelId: ChannelId("done"), fromNode: ctx.node.id,
            toNode: some(NodeId("endNode")), payload: newJObject())]
        )
      ))
    ]
    let res = runGraph(fanGraph, reg, RunConfig(
      runId: RunId("fan-1"),
      executor: concurrentExecutor(2),
      channelRouter: some(newChannelRouter())
    ))
    check(res.status == rsCompleted)
    check(res.finalState.getSlot(SlotId("summary")).get().getStr() == "w1+w2")
