## Fabriques des motifs en boucle critique et toolLoop (SPEC 10.4–10.5, C11.3, SI-21).
import std/[json, options]
import ../core/[ids, types]
import ../roles/factories
import ./contracts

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

