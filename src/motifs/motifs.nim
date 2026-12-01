## Façade de réexportation des huit motifs canoniques et dispatch buildMotif (SPEC 10, C11.3, SI-21).
import std/[options]
import ../core/types
import ./[contracts, motifs_types, motifs_linear, motifs_loops, motifs_multi, motifs_debate_arb, motifs_live_debate]

export contracts, motifs_types, motifs_linear, motifs_loops, motifs_multi, motifs_debate_arb, motifs_live_debate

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
