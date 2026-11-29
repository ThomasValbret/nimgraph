## Registre thread-safe et fabrique par défaut des ToolProvider (I1, R12, R21, R29, SPEC 8.3).
import std/[algorithm, json, locks, strutils, tables]
import ./[types, dev_tools, web_tools, doc_tools, sql_tools]

type
  RegistryEntry = tuple[spec: ToolSpec, fn: ToolFn]

  RegistryStateObj = object
    lock: Lock
    initialized: bool
    entries: Table[string, RegistryEntry]

  RegistryState = ref RegistryStateObj

proc `=destroy`(st: RegistryStateObj) =
  if st.initialized:
    deinitLock(st.lock)

proc newToolProvider*(): ToolProvider =
  ## Construit un ToolProvider vide protégé par verrou et étanche aux exceptions (R21, R29).
  var st = RegistryState(entries: initTable[string, RegistryEntry]())
  initLock(st.lock)
  st.initialized = true

  result = ToolProvider(
    registerTool: proc(spec: ToolSpec, fn: ToolFn) {.gcsafe.} =
      let trimmed = spec.name.strip()
      if trimmed.len == 0:
        raise newException(ValueError, "ToolSpec.name must not be empty")
      if trimmed != spec.name:
        raise newException(ValueError, "ToolSpec.name must not have leading/trailing whitespace")
      if fn.isNil:
        raise newException(ValueError, "ToolFn must not be nil for tool: " & spec.name)
      acquire(st.lock)
      try:
        if st.entries.hasKey(spec.name):
          raise newException(ValueError, "Duplicate tool registration: " & spec.name)
        st.entries[spec.name] = (cloneToolSpec(spec), fn)
      finally:
        release(st.lock),

    hasTool: proc(name: string): bool {.gcsafe.} =
      acquire(st.lock)
      try:
        result = st.entries.hasKey(name)
      finally:
        release(st.lock),

    listTools: proc(): seq[ToolSpec] {.gcsafe.} =
      var keys: seq[string] = @[]
      var specs: seq[ToolSpec] = @[]
      acquire(st.lock)
      try:
        for k in st.entries.keys:
          keys.add(k)
        sort(keys)
        for k in keys:
          specs.add(cloneToolSpec(st.entries[k].spec))
      finally:
        release(st.lock)
      result = specs,

    run: proc(name: string, args: JsonNode): ToolResult {.gcsafe.} =
      var found = false
      var fn: ToolFn = nil
      acquire(st.lock)
      try:
        if st.entries.hasKey(name):
          found = true
          fn = st.entries[name].fn
      finally:
        release(st.lock)

      if not found or fn.isNil:
        result = toolErr("Unknown tool: " & name)
        return

      let safeArgs = if args.isNil: newJObject() else: args
      try:
        var res = fn(safeArgs)
        if res.output.isNil:
          res.output = newJObject()
        if res.meta.isNil:
          res.meta = newJObject()
        result = res
      except CatchableError as e:
        result = toolErr("Tool '" & name & "' failed: " & e.msg)
  )

proc defaultToolProvider*(
  workspaceRoot: string,
  webFetcher: HttpFetcher = HttpFetcher(),
  allowShell: bool = false,
  allowWrite: bool = false,
  shellAllowlist: seq[string] = @[],
  webSearchBackend: WebSearchBackend = WebSearchBackend(),
  webFixturesPath: string = "",
  allowLiveWeb: bool = false
): ToolProvider =
  ## Construit le ToolProvider par défaut enregistrant les 17 outils canoniques (dev, web, doc, sql).
  var p = newToolProvider()
  registerDevTools(
    p,
    workspaceRoot,
    allowWrite = allowWrite,
    allowShell = allowShell,
    shellAllowlist = shellAllowlist
  )

  let effectiveFetcher =
    if not webFetcher.fetch.isNil: webFetcher
    elif allowLiveWeb: newLiveHttpFetcher()
    else: defaultHttpFetcher(webFixturesPath)

  let effectiveSearch =
    if not webSearchBackend.search.isNil: webSearchBackend
    elif allowLiveWeb: newLiveWebSearchBackend(effectiveFetcher)
    else: defaultWebSearchBackend(webFixturesPath)

  registerWebTools(p, effectiveSearch, effectiveFetcher)
  registerDocTools(p, workspaceRoot)
  registerSqlTools(p, workspaceRoot)
  result = p
