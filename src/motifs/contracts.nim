## Contrats sémantiques réutilisables pour les huit motifs canoniques (C1.6, AC1.1).
import std/[json, options]
import ../core/[ids, types, payload]

proc taskContract*(): PayloadContract =
  ## Contrat sémantique de déclenchement de tâche émis par ncStart (C1.6).
  result = makeContract(
    pNode(
      pvtObject,
      optional = [
        ("prompt", pNode(pvtString)),
        ("task", pNode(pvtString))
      ]
    ),
    %*{"semanticRole": "task"}
  )

proc llmEnvelopeNode(roleEnum: openArray[string] = []): PayloadNode =
  let roleNode = if roleEnum.len > 0: pNode(pvtString, enumVals = roleEnum)
                 else: pNode(pvtString)
  let toolCallItem = pNode(
    pvtObject,
    required = [
      ("arguments", pNode(pvtObject)),
      ("id", pNode(pvtString)),
      ("name", pNode(pvtString))
    ]
  )
  result = pNode(
    pvtObject,
    required = [
      ("content", pNode(pvtString)),
      ("finishReason", pNode(pvtString, enumVals = ["content_filter", "length", "stop", "tool_calls"])),
      ("model", pNode(pvtString)),
      ("roleId", roleNode),
      ("slot", pNode(pvtString)),
      ("toolCalls", pNode(pvtArray, items = @[toolCallItem]))
    ],
    optional = [
      ("round", pNode(pvtInt, minVal = some(0.0), maxVal = some(1000.0)))
    ]
  )

proc draftContract*(roleEnum: openArray[string] = []): PayloadContract =
  ## Contrat sémantique de brouillon produit par un nœud LLM (C1.6).
  result = makeContract(llmEnvelopeNode(roleEnum), %*{"semanticRole": "draft"})

proc critiqueContract*(roleEnum: openArray[string] = []): PayloadContract =
  ## Contrat sémantique de critique produit par un nœud LLM (C1.6).
  result = makeContract(llmEnvelopeNode(roleEnum), %*{"semanticRole": "critique"})

proc voteContract*(roleEnum: openArray[string] = []): PayloadContract =
  ## Contrat sémantique de contribution / vote produit par un spécialiste (C1.6).
  result = makeContract(llmEnvelopeNode(roleEnum), %*{"semanticRole": "vote"})

proc toolCallContract*(roleEnum: openArray[string] = []): PayloadContract =
  ## Contrat sémantique d'appel d'outil émis par le planificateur vers ncTool (C1.6).
  result = makeContract(llmEnvelopeNode(roleEnum), %*{"semanticRole": "tool_call"})

proc decisionContract*(roleEnum: openArray[string] = []): PayloadContract =
  ## Contrat sémantique de décision finale produite avant ncEnd (C1.6).
  result = makeContract(llmEnvelopeNode(roleEnum), %*{"semanticRole": "decision"})

proc toolResultContract*(): PayloadContract =
  ## Contrat sémantique du résultat normalisé d'un nœud ncTool (C1.6).
  result = makeContract(
    pNode(
      pvtObject,
      required = [
        ("data", pNode(pvtObject)),
        ("error", pNode(pvtString)),
        ("meta", pNode(pvtObject)),
        ("ok", pNode(pvtBool))
      ],
      optional = [
        ("durationMs", pNode(pvtNumber, minVal = some(0.0), maxVal = some(3600000.0)))
      ]
    ),
    %*{"semanticRole": "tool_result"}
  )

proc mergedContract*(): PayloadContract =
  ## Contrat sémantique d'agrégation produit par un nœud ncMerge (C1.6).
  result = makeContract(
    pNode(
      pvtObject,
      required = [
        ("merged", pNode(pvtObject)),
        ("slot", pNode(pvtString))
      ],
      optional = [
        ("count", pNode(pvtInt, minVal = some(0.0), maxVal = some(10000.0)))
      ]
    ),
    %*{"semanticRole": "merged"}
  )

proc setEdgeContract(g: var GraphDef, edgeIdStr: string, c: PayloadContract) =
  for i in 0 ..< g.edges.len:
    if $g.edges[i].id == edgeIdStr:
      g.edges[i].payloadContract = some(c)

proc setNodeContract(g: var GraphDef, nodeIdStr: string, c: PayloadContract) =
  for i in 0 ..< g.nodes.len:
    if $g.nodes[i].id == nodeIdStr:
      g.nodes[i].payloadContract = some(c)

const
  SelectContinuerArchitect* = "continuer:architect"
  SelectContinuerReviewer* = "continuer:reviewer"
  SelectContinuerPass* = "continuer:pass"
  SelectContinuerDuelA* = "continuer:duel_a"
  SelectContinuerDuelB* = "continuer:duel_b"
  SelectCloturer* = "cloturer"

proc speakerSelectionValues*(includeDuel: bool): seq[string] =
  ## Valeurs fermées du sélecteur (somme continuer(participant)|cloturer encodée en énumération C1).
  result = @[
    SelectContinuerArchitect,
    SelectContinuerReviewer,
    SelectContinuerPass,
    SelectCloturer
  ]
  if includeDuel:
    result.add(SelectContinuerDuelA)
    result.add(SelectContinuerDuelB)

proc speakerSelectContract*(includeDuel: bool = false): PayloadContract =
  ## Contrat de sortie du modérateur-sélecteur : content ∈ énumération fermée (C1, W5.3).
  let vals = speakerSelectionValues(includeDuel)
  result = makeContract(
    pNode(
      pvtObject,
      required = [
        ("content", pNode(pvtString, enumVals = vals)),
        ("finishReason", pNode(pvtString, enumVals = ["content_filter", "length", "stop", "tool_calls"])),
        ("model", pNode(pvtString)),
        ("roleId", pNode(pvtString)),
        ("slot", pNode(pvtString)),
        ("toolCalls", pNode(pvtArray, items = @[
          pNode(
            pvtObject,
            required = [
              ("arguments", pNode(pvtObject)),
              ("id", pNode(pvtString)),
              ("name", pNode(pvtString))
            ]
          )
        ]))
      ]
    ),
    %*{
      "semanticRole": "speaker_selection",
      "closedSum": ["continuer(participant)", "cloturer"],
      "costModel": "one_moderator_call_per_turn"
    }
  )

proc passContributionContract*(): PayloadContract =
  ## Contrat du jeton de passe typé (tour sans contribution verbale, W5.3).
  result = makeContract(
    pNode(
      pvtObject,
      required = [
        ("kind", pNode(pvtString, enumVals = ["pass"])),
        ("slot", pNode(pvtString))
      ]
    ),
    %*{"semanticRole": "typed_pass"}
  )

proc attachMotifContracts*(g: GraphDef, motifName: string): GraphDef =
  ## Attache les contrats sémantiques de charge utile aux nœuds et arêtes d'un motif (C1.6).
  var res = g
  let t = taskContract()
  let m = mergedContract()
  let tr = toolResultContract()
  res.setNodeContract("start", t)

  case motifName
  of "sequential":
    let dA = draftContract(["architect"])
    let dB = draftContract(["developer"])
    let dec = decisionContract(["reviewer"])
    res.setNodeContract("step_a", dA)
    res.setNodeContract("step_b", dB)
    res.setNodeContract("step_c", dec)
    res.setEdgeContract("e1", t)
    res.setEdgeContract("e2", dA)
    res.setEdgeContract("e3", dB)
    res.setEdgeContract("e4", dec)
  of "router":
    let decA = decisionContract(["architect"])
    let decB = decisionContract(["developer"])
    res.setNodeContract("route_decider", t)
    res.setNodeContract("branch_alpha", decA)
    res.setNodeContract("branch_beta", decB)
    res.setEdgeContract("e1", t)
    res.setEdgeContract("e2", t)
    res.setEdgeContract("e3", t)
    res.setEdgeContract("e4", decA)
    res.setEdgeContract("e5", decB)
  of "fanOutFanIn":
    let vA = voteContract(["architect"])
    let vB = voteContract(["developer"])
    let vC = voteContract(["reviewer"])
    res.setNodeContract("worker_a", vA)
    res.setNodeContract("worker_b", vB)
    res.setNodeContract("worker_c", vC)
    res.setNodeContract("barrier_merge", m)
    res.setEdgeContract("e1", t)
    res.setEdgeContract("e2", t)
    res.setEdgeContract("e3", t)
    res.setEdgeContract("e4", vA)
    res.setEdgeContract("e5", vB)
    res.setEdgeContract("e6", vC)
    res.setEdgeContract("e7", m)
  of "critiqueLoop":
    let dr = draftContract(["developer"])
    let cr = critiqueContract(["reviewer"])
    res.setNodeContract("producer", dr)
    res.setNodeContract("critic", cr)
    res.setNodeContract("loop_gate", cr)
    res.setEdgeContract("e1", t)
    res.setEdgeContract("e2", dr)
    res.setEdgeContract("e3", cr)
    res.setEdgeContract("e4", cr)
    res.setEdgeContract("e5", cr)
  of "toolLoop":
    let tc = toolCallContract(["researcher"])
    let dec = decisionContract(["researcher"])
    res.setNodeContract("planner", tc)
    res.setNodeContract("tool_exec", tr)
    res.setNodeContract("tool_gate", tr)
    res.setNodeContract("synthesizer", dec)
    res.setEdgeContract("e1", t)
    res.setEdgeContract("e2", tc)
    res.setEdgeContract("e3", tr)
    res.setEdgeContract("e4", tr)
    res.setEdgeContract("e5", tr)
    res.setEdgeContract("e6", dec)
  of "supervisor":
    let dr = draftContract(["moderator"])
    let vA = voteContract(["architect"])
    let vD = voteContract(["developer"])
    let dec = decisionContract(["moderator"])
    res.setNodeContract("supervisor_plan", dr)
    res.setNodeContract("worker_arch", vA)
    res.setNodeContract("worker_dev", vD)
    res.setNodeContract("barrier", m)
    res.setNodeContract("supervisor_synth", dec)
    res.setEdgeContract("e1", t)
    res.setEdgeContract("e2", dr)
    res.setEdgeContract("e3", dr)
    res.setEdgeContract("e4", vA)
    res.setEdgeContract("e5", vD)
    res.setEdgeContract("e6", m)
    res.setEdgeContract("e7", dec)
  of "concurrentPanel":
    let vA = voteContract(["architect"])
    let vR = voteContract(["reviewer"])
    let vS = voteContract(["sql_auditor"])
    res.setNodeContract("panel_arch", vA)
    res.setNodeContract("panel_rev", vR)
    res.setNodeContract("panel_sql", vS)
    res.setNodeContract("panel_merge", m)
    res.setEdgeContract("e1", t)
    res.setEdgeContract("e2", t)
    res.setEdgeContract("e3", t)
    res.setEdgeContract("e4", vA)
    res.setEdgeContract("e5", vR)
    res.setEdgeContract("e6", vS)
    res.setEdgeContract("e7", m)
  of "debate":
    let cA = critiqueContract(["architect"])
    let cR = critiqueContract(["reviewer"])
    let dec = decisionContract(["moderator"])
    res.setNodeContract("debater_arch", cA)
    res.setNodeContract("debater_rev", cR)
    res.setNodeContract("round_merge", m)
    res.setNodeContract("debate_gate", m)
    res.setNodeContract("round_bcast", m)
    res.setNodeContract("moderator_close", dec)
    res.setEdgeContract("e1", t)
    res.setEdgeContract("e2", t)
    res.setEdgeContract("e3", cA)
    res.setEdgeContract("e4", cR)
    res.setEdgeContract("e5", m)
    res.setEdgeContract("e6", m)
    res.setEdgeContract("e7", m)
    res.setEdgeContract("e8", m)
    res.setEdgeContract("e9", m)
    res.setEdgeContract("e10", dec)
  of "debateArbitration":
    var includeDuel = false
    for n in res.nodes:
      if $n.id == "seat_duel_a":
        includeDuel = true
        break
    let sel = speakerSelectContract(includeDuel)
    let cA = critiqueContract(["architect"])
    let cR = critiqueContract(["reviewer"])
    # Conserver le payloadContract du sélecteur s'il est déjà posé par la fabrique.
    var hasSel = false
    for n in res.nodes:
      if $n.id == "moderator_select" and n.payloadContract.isSome:
        hasSel = true
        break
    if not hasSel:
      res.setNodeContract("moderator_select", sel)
    res.setNodeContract("seat_architect", cA)
    res.setNodeContract("seat_reviewer", cR)
    # Les nœuds concat (typed_pass/floor_sink/close_out) émettent merged:string —
    # hors forme object de mergedContract (C1.6) ; pas de payloadContract sur ces arêtes.
    res.setEdgeContract("e_start", t)
    res.setEdgeContract("e_mod_r", sel)
    res.setEdgeContract("e_arch_floor", cA)
    res.setEdgeContract("e_rev_floor", cR)
    if includeDuel:
      res.setNodeContract("seat_duel_a", cA)
      res.setNodeContract("seat_duel_b", cR)
      res.setEdgeContract("e_duel_a_floor", cA)
      res.setEdgeContract("e_duel_b_floor", cR)
  of "liveDebate":
    # SI-36 : intention/parole/interception — charges libres string ; tribune comme SI-33.
    res.setEdgeContract("e_start", t)
  else:
    discard
  result = res
