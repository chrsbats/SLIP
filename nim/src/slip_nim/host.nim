import ./[core, value]

proc asSlip*(value: SlipValue; scope: ScopeRef): SlipValue =
  discard scopeParent(value, scope)
  value

proc installHost*(root: ScopeRef; hostData = noneValue()) =
  let loader = if hostData.kind == vkNone:
      nativeFunction("host-data", 1, 1,
        proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
          raise newException(ValueError, "host-data is not configured"))
    else: hostData
  if not isFunction(loader): raise newException(ValueError, "host-data must be callable")
  bindLocal(root, "host-data", loader)
  bindLocal(root, "host-object", nativeFunction("host-object", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      let value = if args[0].kind in {vkScope, vkList, vkDict}: args[0]
                  else: invoke(loader, [args[0]], scope)
      asSlip(value, scope)))
  bindLocal(root, "as-slip", nativeFunction("as-slip", 1, 1,
    proc(args: seq[SlipValue]; scope: ScopeRef; stack: var Stack): SlipValue =
      asSlip(args[0], scope)))
