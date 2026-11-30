## Types et catalogue des huit motifs canoniques (SPEC 10, C11.3, SI-21).
import std/[options]
import ../core/types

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

