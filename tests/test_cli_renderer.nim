## Suite hors-ligne du rendu coloré juxtaposé de la CLI (P6, R3, R38, C11.4).
import std/[unittest, json, strutils, tables, unicode]
import core/[ids, types]
import cli/renderer
import cli_test_support

suite "CLI Renderer (P6, R3, R38, C11.4)":
  test "P6/R3/R38: renderer UTF-8 display width, juxtaposed columns, fallback, and --no-color":
    check(runeDisplayWidth(Rune('A')) == 1)
    check(runeDisplayWidth(Rune(0x0301)) == 0) # combining acute
    check(runeDisplayWidth(Rune(0x65E5)) == 2) # 日
    check(runeDisplayWidth(Rune(0x1F680)) == 2) # 🚀
    check(runeDisplayWidth(Rune(0x2705)) == 2) # ✅
    check(visibleWidth("\e[36marchitect\e[0m") == 9)

    let events = @[
      InfoEvent(seq: 1, timestampMs: 1, nodeId: NodeId("n1"), interlocutorId: InterlocutorId("architect"),
        kind: "utterance", text: "éàü日本語テスト — 🚀✨ verification " & repeat("x", 80)),
      InfoEvent(seq: 2, timestampMs: 2, nodeId: NodeId("n2"), interlocutorId: InterlocutorId("reviewer"),
        kind: "utterance", text: "line1\n\nline3 ✅"),
      InfoEvent(seq: 3, timestampMs: 3, nodeId: NodeId("n3"), interlocutorId: InterlocutorId("sql_auditor"),
        kind: "tool", text: "sql_check: ok")
    ]

    # Juxtaposed at width 60 and boundary width 40
    for w in [60, 40]:
      let rendered = renderEvents(events, layout = "juxtaposed", width = w, noColor = false)
      check("\e[36m" in rendered)
      check("\e[33m" in rendered or "\e[32m" in rendered)
      check("\e[0m" in rendered)
      check("-+-" in rendered)
      for ln in rendered.splitLines():
        check(visibleWidth(ln) <= w)

    # Narrow width 39 falls back to stream
    let narrow = renderEvents(events, layout = "juxtaposed", width = 39, noColor = false)
    check("-+-" notin narrow)
    check("[architect]" in stripAnsiStr(narrow))
    for ln in narrow.splitLines():
      check(visibleWidth(ln) <= 39)

    # Single interlocutor falls back to stream
    let single = renderEvents(@[events[0]], layout = "juxtaposed", width = 80, noColor = false)
    check("-+-" notin single)
    check("[architect]" in stripAnsiStr(single))

    # --no-color and NO_COLOR strip all ANSI escapes
    let noCol1 = renderEvents(events, layout = "juxtaposed", width = 80, noColor = true)
    let noCol2 = renderEvents(events, layout = "juxtaposed", width = 80, noColor = false, noColorEnv = "1")
    check("\e[" notin noCol1)
    check("\e[" notin noCol2)

    # Duplicate RoleSpec colors are deduplicated cleanly
    let dupRoles = @[
      RoleSpec(schemaVersion: "1.0", id: "architect", interlocutorId: InterlocutorId("architect"), color: "cyan"),
      RoleSpec(schemaVersion: "1.0", id: "reviewer", interlocutorId: InterlocutorId("reviewer"), color: "cyan")
    ]
    let cmap = assignInterlocutorColors(@[events[0], events[1]], dupRoles)
    check(cmap["architect"] != cmap["reviewer"])

  test "M5-R2 #2 & #6: stream --no-color, unclosed ANSI stripping, CJK width fallback, and C0/DEL/C1 control stripping":
    let unclosedEvents = @[
      InfoEvent(seq: 1, timestampMs: 1, nodeId: NodeId("n1"), interlocutorId: InterlocutorId("alice"),
        kind: "utterance", text: "\e[31mUNCLOSED_RED", meta: newJObject()),
      InfoEvent(seq: 2, timestampMs: 2, nodeId: NodeId("n2"), interlocutorId: InterlocutorId("bob"),
        kind: "utterance", text: "ok\x07\x08\x7f\u0085\tline1\nline2", meta: newJObject())
    ]

    for layoutMode in ["stream", "juxtaposed"]:
      for w in [39, 40, 60]:
        let outNoCol = renderEvents(unclosedEvents, layout = layoutMode, width = w, noColor = true)
        check("\e" notin outNoCol)
        check("UNCLOSED_RED" in outNoCol)
        check("\x07" notin outNoCol)
        check("\x08" notin outNoCol)
        check("\x7f" notin outNoCol)
        check("\u0085" notin outNoCol)
        check("\t" notin outNoCol)

        let outEnvNoCol = renderEvents(unclosedEvents, layout = layoutMode, width = w, noColor = false, noColorEnv = "1")
        check("\e" notin outEnvNoCol)

    let outStreamCol = renderEvents(@[unclosedEvents[0]], layout = "stream", width = 80, noColor = false)
    check("\e[31m" notin outStreamCol)
    check(outStreamCol == "\e[36m[alice]\e[0m UNCLOSED_RED")

    let outJuxCol = renderEvents(unclosedEvents, layout = "juxtaposed", width = 50, noColor = false)
    check("\e[31m" notin outJuxCol)
    check("ok line1" in stripAnsiStr(outJuxCol))

    # 11 interlocutors at width=41 requires >= 52 for 2-cell columns, so falls back to stream preserving CJK '日'
    var elevenEvents: seq[InfoEvent] = @[]
    for i in 0 ..< 11:
      let txt = if i == 0: "日" else: "A"
      elevenEvents.add(InfoEvent(
        seq: int64(i + 1),
        timestampMs: int64(i + 1),
        nodeId: NodeId("n" & $i),
        interlocutorId: InterlocutorId("u" & $i),
        kind: "utterance",
        text: txt,
        meta: newJObject()
      ))
    let cjkFallback = renderEvents(elevenEvents, layout = "juxtaposed", width = 41, noColor = true)
    check("-+-" notin cjkFallback)
    check("日" in cjkFallback)
    for ln in cjkFallback.splitLines():
      check(visibleWidth(ln) <= 41)
