## Suite de tests hors-ligne du chargeur de rôles JSON et audits statiques (T1, D7, I2, R2, R9, R12, R32).
import std/[unittest, json, options, os, strutils]
import core/types
import store/store except canonicalJson, toCanonicalJsonString
import tools/[types, provider]
import roles/roles
import roles_test_support

suite "Roles Loader & Audits (T1, I2, R9, R12, R32)":
  test "T1/D7/R2: static audit of src/roles/*.nim for zero inheritance and zero forbidden imports":
    const loaderSrc = staticRead("../src/roles/loader.nim")
    const factoriesSrc = staticRead("../src/roles/factories.nim")
    const rolesSrc = staticRead("../src/roles/roles.nim")
    for src in [loaderSrc, factoriesSrc, rolesSrc]:
      for pat in ["of RootObj", "of CatchableError", "of Exception"]:
        check(not src.contains(pat))
      for line in src.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("import ") or trimmed.startsWith("from "):
          for modName in [
            "os", "times", "random", "httpclient", "envvars",
            "threadpool", "channels", "motifs", "cli"
          ]:
            check(not trimmed.contains("/" & modName))
            check(not trimmed.contains(" " & modName))
            check(not trimmed.contains("," & modName))
            check(not trimmed.contains("[" & modName))

  test "I2/R9/R12/R32: loadRolesDir loads canonical roles sorted and rejects bad inputs":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    # SI-36 : intent_announcer, interceptor, speech_orator (1.1) s'ajoutent au catalogue.
    check(catRes.catalog.roles.len == 10)
    let expectedIds = @[
      "architect", "developer", "intent_announcer", "interceptor", "moderator",
      "moderator_selector", "researcher", "reviewer", "speech_orator", "sql_auditor"
    ]
    let roles11 = ["intent_announcer", "interceptor", "moderator_selector", "speech_orator"]
    var gotIds: seq[string] = @[]
    var colors: seq[string] = @[]
    for r in catRes.catalog.roles:
      gotIds.add(r.id)
      colors.add(r.color)
      if r.id in roles11:
        check(r.schemaVersion == "1.1")
        check(r.outputContract.isSome)
      else:
        check(r.schemaVersion == "1.0")
      check(r.model == "mock-model")
      check(r.temperature == UnsetTemperatureSentinel)
    check(gotIds == expectedIds)
    check(colors == @["cyan", "green", "cyan", "yellow", "red", "red", "magenta", "yellow", "cyan", "blue"])

    let singleRes = loadRoleFile("roles/architect.json")
    check(singleRes.ok)
    check(singleRes.role.id == "architect")
    check(singleRes.role.allowedTools == @["doc_index", "doc_search", "doc_extract"])

    # Round-trip preserving optional temperature, maxTokens, and I5 slots in meta
    let customRaw = """{
      "schemaVersion": "1.0",
      "id": "custom_role",
      "name": "Custom",
      "interlocutorId": "custom_iid",
      "color": "cyan",
      "systemPrompt": "Be precise.",
      "model": "mock-model",
      "allowedTools": ["doc_search"],
      "temperature": 0.25,
      "maxTokens": 512,
      "slots": ["input_a", "output_b"],
      "meta": {"tier": 1}
    }"""
    let parsedCustom = parseRoleSpecJson(customRaw)
    check(parsedCustom.ok)
    check(parsedCustom.role.temperature == 0.25)
    check(parsedCustom.role.maxTokens == 512)
    check(parsedCustom.role.meta.hasKey("slots"))
    let reJson = roleSpecToJson(parsedCustom.role)
    let reparsed = roleSpecFromJson(reJson)
    check(reparsed.ok)
    check(toCanonicalJsonString(roleSpecToJson(reparsed.role)) == toCanonicalJsonString(reJson))

    # Fail-closed validation checks
    check(not parseRoleSpecJson("""{"id": "x", "systemPrompt": "y"}""").ok)
    let badVer = parseRoleSpecJson("""{"schemaVersion": "9.9", "id": "x", "systemPrompt": "y"}""")
    check(not badVer.ok)
    check(badVer.error.get().kind == ekVersion)
    let v11MissingOc = parseRoleSpecJson("""{"schemaVersion": "1.1", "id": "r11", "systemPrompt": "Be strict."}""")
    check(not v11MissingOc.ok)
    check(v11MissingOc.error.get().code == "errMissingOutputContract")
    let v11ValidOc = parseRoleSpecJson("""{
      "schemaVersion": "1.1",
      "id": "r11_ok",
      "systemPrompt": "Be strict.",
      "outputContract": {"type": "object", "required": {"content": {"type": "string"}}}
    }""")
    check(v11ValidOc.ok)
    check(v11ValidOc.role.schemaVersion == "1.1")
    check(v11ValidOc.role.outputContract.isSome)
    check(not parseRoleSpecJson("""{"schemaVersion": "1.0", "id": "", "systemPrompt": "y"}""").ok)
    check(not parseRoleSpecJson("""{"schemaVersion": "1.0", "id": "x", "systemPrompt": "y", "temperature": 3.5}""").ok)
    check(not parseRoleSpecJson("""{"schemaVersion": "1.0", "id": "x", "systemPrompt": "y", "maxTokens": 0}""").ok)
    check(not parseRoleSpecJson("""{"schemaVersion": "1.0", "id": "x", "systemPrompt": "y", "allowedTools": [""]}""").ok)

    # Duplicate role id across files fails closed
    let dupDir = makeTempWorkspace("dup_roles")
    defer: removeDir(dupDir)
    let st = newFileStore(dupDir)
    check(st.saveJson("a.json", %*{"schemaVersion": "1.0", "id": "dup", "systemPrompt": "A"}).ok)
    check(st.saveJson("b.json", %*{"schemaVersion": "1.0", "id": "dup", "systemPrompt": "B"}).ok)
    let dupRes = loadRolesDir(dupDir)
    check(not dupRes.ok)
    check(dupRes.error.get().code == "errDuplicateRoleId")

    # Nonexistent or empty roles directory fails closed (D6, R32)
    let missingDirRes = loadRolesDir(dupDir / "does_not_exist_subdir")
    check(not missingDirRes.ok)
    check(missingDirRes.error.isSome)
    check(missingDirRes.error.get().kind == ekValidation)
    check(missingDirRes.error.get().code == "errRolesDirEmptyOrMissing")

    let emptyDir = makeTempWorkspace("empty_roles")
    defer: removeDir(emptyDir)
    let emptyDirRes = loadRolesDir(emptyDir)
    check(not emptyDirRes.ok)
    check(emptyDirRes.error.isSome)
    check(emptyDirRes.error.get().kind == ekValidation)
    check(emptyDirRes.error.get().code == "errRolesDirEmptyOrMissing")

  test "doc_check passes with zero missing doc-comments on src/roles and src/motifs":
    let prov = defaultToolProvider(".")
    let rCheck = prov.run("doc_check", %*{"path": "src/roles"})
    check(rCheck.ok)
    check(rCheck.output["passed"].getBool())
    let mCheck = prov.run("doc_check", %*{"path": "src/motifs"})
    check(mCheck.ok)
    check(mCheck.output["passed"].getBool())
