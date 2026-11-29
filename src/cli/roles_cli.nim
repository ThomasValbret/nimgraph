## Résolution récursive des catalogues RoleSpec pour la CLI et les sous-graphes (I8, R32, C11.1).
import std/[algorithm, json, options, os, strutils]
import ../core/[ids, types, graph]
import ../roles/loader
import ./[cli_types, subgraph_norm]

proc defaultFallbackRoleColor(roleId: string): string =
  case roleId
  of "architect": result = "cyan"
  of "developer": result = "green"
  of "reviewer": result = "yellow"
  of "researcher": result = "magenta"
  of "sql_auditor": result = "blue"
  of "moderator": result = "red"
  else: result = ""

proc makeFallbackRole(roleId: string, iid: InterlocutorId): RoleSpec =
  var tools: seq[string] = @[]
  for t in CanonicalTools:
    tools.add(t)
  let effIid = if not iid.isEmpty(): iid else: InterlocutorId(roleId)
  result = RoleSpec(
    schemaVersion: CurrentSchemaVersion,
    id: roleId,
    name: roleId,
    interlocutorId: effIid,
    color: defaultFallbackRoleColor(roleId),
    systemPrompt: "Role " & roleId,
    model: "",
    allowedTools: tools,
    temperature: UnsetTemperatureSentinel,
    maxTokens: 0,
    meta: newJObject()
  )

proc resolveRolesRecursive(curGraph: GraphDef, requireExplicit: bool,
                           roles: var seq[RoleSpec]): Option[string] =
  for n in curGraph.nodes:
    let rid = n.roleId.strip()
    if rid.len > 0 and findRole(roles, rid).isNone:
      if requireExplicit:
        result = some("Node '" & $n.id & "' references unknown roleId '" & rid & "'")
        return
      else:
        roles.add(makeFallbackRole(rid, n.interlocutorId))

    if n.category == ncSubgraph:
      let subOpt = getInlineSubgraphJson(n)
      if subOpt.present:
        if subOpt.node.kind != JObject:
          result = some("Invalid inline subgraph on '" & $n.id & "': subgraph must be a JSON object")
          return
        let decRes = graphFromJson(subOpt.node)
        if decRes.issue.isSome:
          result = some("Invalid inline subgraph on '" & $n.id & "': " & decRes.issue.get().message)
          return
        let subErr = resolveRolesRecursive(decRes.graph, requireExplicit, roles)
        if subErr.isSome:
          result = subErr
          return
  result = none(string)

proc resolveRoles*(g: GraphDef, rolesDir: string, requireExplicit: bool,
                   appDir: string, isDemo: bool = false): RoleResolveResult =
  ## Résout le catalogue RoleSpec depuis --roles, cwd/roles ou repli déterministe récursif (I8, R32).
  var roles: seq[RoleSpec] = @[]
  if requireExplicit:
    let catRes = loadRolesDir(rolesDir)
    if not catRes.ok:
      let msg = if catRes.error.isSome: catRes.error.get().message else: "Failed loading roles directory"
      result = RoleResolveResult(ok: false, roles: @[], error: msg)
      return
    roles = catRes.catalog.roles
    let errOpt = resolveRolesRecursive(g, true, roles)
    if errOpt.isSome:
      result = RoleResolveResult(ok: false, roles: @[], error: errOpt.get())
      return
    result = RoleResolveResult(ok: true, roles: roles, error: "")
    return

  let cwdRoles = getCurrentDir() / "roles"
  if dirExists(cwdRoles):
    let catRes = loadRolesDir(cwdRoles)
    if catRes.ok:
      roles = catRes.catalog.roles
    else:
      let msg = if catRes.error.isSome: catRes.error.get().message else: "Failed loading roles directory: " & cwdRoles
      result = RoleResolveResult(ok: false, roles: @[], error: msg)
      return
  elif isDemo and appDir.len > 0:
    let binParentRoles = parentDir(appDir) / "roles"
    if dirExists(binParentRoles):
      let catRes = loadRolesDir(binParentRoles)
      if catRes.ok:
        roles = catRes.catalog.roles
      else:
        let msg = if catRes.error.isSome: catRes.error.get().message else: "Failed loading roles directory: " & binParentRoles
        result = RoleResolveResult(ok: false, roles: @[], error: msg)
        return

  let errOpt = resolveRolesRecursive(g, false, roles)
  if errOpt.isSome:
    result = RoleResolveResult(ok: false, roles: @[], error: errOpt.get())
    return

  sort(roles, proc(a, b: RoleSpec): int = cmp(a.id, b.id))
  result = RoleResolveResult(ok: true, roles: roles, error: "")
