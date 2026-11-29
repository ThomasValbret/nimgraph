## Types, politique et constructeurs d'options de la surface de contrôle CLI (P1-P6, D7, I1).
import std/[strutils, tables]

const
  CliVersion* = "0.1.0"
  DefaultMaxBudgetCeilingEur* = 10.0

type
  PolicyTier* = enum
    cpStatic = "static"
    cpFixed = "fixed"
    cpBoundedDynamic = "bounded_dynamic"
    cpHostAttached = "host_attached"

  FlagKind* = enum
    fkBool = "bool"
    fkString = "string"
    fkInt = "int"
    fkFloat = "float"
    fkEnum = "enum"

  FlagDef* = object
    name*: string
    shortName*: string
    kind*: FlagKind
    policyTier*: PolicyTier
    enumValues*: seq[string]
    hasMinInt*: bool
    minInt*: int
    hasMaxInt*: bool
    maxInt*: int
    hasMinFloat*: bool
    minFloat*: float
    hasMaxFloat*: bool
    maxFloat*: float
    exclusiveMaxFloat*: bool
    defaultVal*: string
    valueHint*: string
    description*: string

  SubcommandDef* = object
    name*: string
    summary*: string
    positionalHint*: string
    minPositional*: int
    maxPositional*: int
    flags*: seq[FlagDef]
    policyTier*: PolicyTier

  ControlPolicy* = object
    allowedCommands*: seq[string]
    allowWrite*: bool
    allowShell*: bool
    allowLiveLlm*: bool
    allowLiveWeb*: bool
    maxBudgetCeilingEur*: float
    minWidth*: int
    minConcurrency*: int

  ControlSpec* = object
    programName*: string
    version*: string
    summary*: string
    subcommands*: seq[SubcommandDef]
    policy*: ControlPolicy

  ParsedCommand* = object
    ok*: bool
    exitCode*: int
    showHelp*: bool
    helpTarget*: string
    subcommand*: string
    positionals*: seq[string]
    flags*: OrderedTable[string, string]
    error*: string

proc defaultControlPolicy*(): ControlPolicy =
  ## Retourne la politique CLI par défaut avec garde budgétaire < 10 EUR et confinement workspace (P2-P4).
  result = ControlPolicy(
    allowedCommands: @["run", "resume", "replay", "validate", "inspect", "nodes", "motifs", "demo", "help"],
    allowWrite: true,
    allowShell: true,
    allowLiveLlm: true,
    allowLiveWeb: false,
    maxBudgetCeilingEur: DefaultMaxBudgetCeilingEur,
    minWidth: 1,
    minConcurrency: 1
  )

proc boolFlag*(name, desc: string; shortName = ""; defaultVal = "false"; tier = cpStatic): FlagDef =
  ## Construit une option booléenne statique (P1).
  result = FlagDef(
    name: name,
    shortName: shortName,
    kind: fkBool,
    policyTier: tier,
    defaultVal: defaultVal,
    description: desc
  )

proc strFlag*(name, hint, desc: string; defaultVal = ""; tier = cpHostAttached): FlagDef =
  ## Construit une option chaîne (P1).
  result = FlagDef(
    name: name,
    kind: fkString,
    policyTier: tier,
    defaultVal: defaultVal,
    valueHint: hint,
    description: desc
  )

proc enumFlag*(name: string, values: seq[string], defaultVal, desc: string; tier = cpFixed): FlagDef =
  ## Construit une option énumérée fermée (P1).
  result = FlagDef(
    name: name,
    kind: fkEnum,
    policyTier: tier,
    enumValues: values,
    defaultVal: defaultVal,
    valueHint: values.join("|"),
    description: desc
  )

proc intFlag*(name, hint, desc, defaultVal: string; minVal: int; tier = cpBoundedDynamic): FlagDef =
  ## Construit une option entière bornée (P1).
  result = FlagDef(
    name: name,
    kind: fkInt,
    policyTier: tier,
    hasMinInt: true,
    minInt: minVal,
    defaultVal: defaultVal,
    valueHint: hint,
    description: desc
  )

proc floatFlag*(name, hint, desc: string; minVal, maxVal: float;
               exclusiveMax = true; tier = cpBoundedDynamic): FlagDef =
  ## Construit une option flottante bornée (P1).
  result = FlagDef(
    name: name,
    kind: fkFloat,
    policyTier: tier,
    hasMinFloat: true,
    minFloat: minVal,
    hasMaxFloat: true,
    maxFloat: maxVal,
    exclusiveMaxFloat: exclusiveMax,
    valueHint: hint,
    description: desc
  )

