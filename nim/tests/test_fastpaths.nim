import std/[json, os, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

proc run(source: string): SlipValue = newEvaluator(parser, backgroundIO = false).run(source)

suite "ordinary native execution contracts":
  test "ordinary data replaces definitions without changing retained generics":
    check toJson(run("""
      f: fn {n} [n + 1]
      saved: core-function `f`
      f: 7
      data: #{f: fn {n} [n + 2]}
      previous: core-function `data.f`
      data.f: 9
      #[f, data.f, saved 1, previous 1]
    """)) == %[7, 9, 2, 3]

  test "plain-name reads dereference live getters once at execution":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var outerReads, innerReads = 0
    var current = 7
    let inner = getterValue(proc(scope: ScopeRef): SlipValue =
      inc innerReads
      intValue(current))
    scopeSet(evaluator.scope, "live", getterValue(proc(scope: ScopeRef): SlipValue =
      inc outerReads
      inner))
    discard evaluator.run("read-live: fn {} [live]")
    check outerReads == 0 and innerReads == 0
    check evaluator.run("read-live").intVal == 7
    current = 9
    check evaluator.run("read-live").intVal == 9
    check outerReads == 2 and innerReads == 2

  test "plain assignments shadow locally and protect reserved metadata":
    check toJson(run("""
      x: 7
      f: fn {} [x: 9; x]
      target: scope #{x: 11}
      here: current-scope
      result: run-with [x: 13; current-scope] target
      rejected: do [meta: 1]
      #[f, x, target.x, result = here, rejected.status]
    """)) == %*[9, 7, 13, true, "`err`"]

  test "a previously sole method sees later extensions through its saved identity":
    check toJson(run("""
      choose: fn {n} [n + 1]
      saved: core-function `choose`
      before: saved 1
      choose: fn {n: `string`} ['text']
      #[before, saved 2, saved 'value']
    """)) == %*[2, 3, "text"]

  test "a sole method observes guards attached after previous calls":
    check toJson(run("""
      f: fn {n} [n + 1]
      before: f 1
      where f [n > 0]
      rejected: do [f -1]
      #[before, f 2, rejected.status]
    """)) == %*[2, 3, "`err`"]

  test "sole method dispatch checks live annotations and receiving arity":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("f: fn {n} [return n]")
    check evaluator.run("f 7").intVal == 7
    let parameter = scopeGet(evaluator.scope, "f").funcVal.methods[0].sig.params[0]
    parameter.typed = true
    parameter.annotation = pathValue("string")
    check toJson(evaluator.run("do [f 7]"))["status"] == %"`err`"
    check evaluator.run("f 'value'").strVal == "value"
    for source in ["call f #[]", "call f #['a', 'b']"]:
      check toJson(evaluator.run("do [" & source & "]"))["status"] == %"`err`"

  test "Scope effects belong to the caller then parent or a fresh standalone owner":
    let parent = newScopeRef()
    let caller = newScopeRef()
    let inherited = newScopeRef(parent)
    let called = newScopeRef(parent, caller)
    let callerOnly = newScopeRef(caller = caller)
    check parent.effects != caller.effects
    check inherited.effects == parent.effects
    check called.effects == caller.effects
    check callerOnly.effects == caller.effects
    called.effects.items.add(intValue(7))
    check parent.effects.items.len == 0
    check caller.effects.items.len == 1

  test "Scope metadata retains identity parent caller and normal growth":
    let parent = newScopeRef()
    let caller = newScopeRef()
    let child = newScopeRef(parent, caller)
    let metadata = child.meta
    let identity = metaGet(metadata, "type-id")
    for index in 0 ..< 32:
      dictSet(metadata, stringValue("extra-" & $index), intValue(index))
    check child.meta == metadata
    check metaGet(metadata, "parent").scopeVal == parent
    check metaGet(metadata, "caller").scopeVal == caller
    check valueEqual(metaGet(metadata, "type-id"), identity)
    check metaGet(metadata, "extra-31").intVal == 31
    check not valueEqual(metaGet(newScopeRef().meta, "type-id"), identity)

  test "argument collection preserves required optional rest and pipe boundaries":
    check toJson(run("""
      pack: fn {first, rest...} [#[first, rest]]
      #[core-add 1 2, 1 |core-add 2, range 3 |reverse, range 1 4,
        range 1 6 2, pack 1 2 |reverse]
    """)) == %*[3, 3, [2, 1, 0], [1, 2, 3], [1, 3, 5], [[2], 1]]
    expect ValueError: discard run("keep: fn {value} [return value]; keep |core-add")
    for source in ["core-add 1", "call core-add #[1, 2, 3]", "range"]:
      check toJson(run("do [" & source & "]"))["status"] == %"`err`"

  test "if reads only its selected deferred branch and retains supplied data":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var reads = 0
    let selected = getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      intValue(7))
    scopeSet(evaluator.scope, "selected", selected)
    scopeSet(evaluator.scope, "unexpected", getterValue(proc(scope: ScopeRef): SlipValue =
      raise newException(ValueError, "unselected branch")))
    check evaluator.run("if [true] selected unexpected").intVal == 7
    check evaluator.run("if [false] unexpected selected").intVal == 7
    check reads == 2
    let supplied = invoke(scopeGet(evaluator.root, "if"),
                          @[boolValue(true), selected, noneValue()], evaluator.scope)
    check supplied.kind == vkGet and supplied.getVal == selected.getVal
    check reads == 2
    check evaluator.run("if [false] [8]").kind == vkNone
    check toJson(evaluator.run("do [if true]"))["status"] == %"`err`"
    check evaluator.run("f: fn {} [if [true] [return 7] [99]; 100]; f").intVal == 7

  test "foreach visits live positions during source mutation":
    check toJson(run("""
      xs: #[1, 2, 3]
      seen: #[]
      foreach {x} xs [
        seen: add seen x
        if [x = 1] [xs[1]: 9; ~xs[2]; xs[2:2]: #[4, 5]]
      ]
      #[seen, xs]
    """)) == %*[[1, 9, 4, 5], [1, 9, 4, 5]]

  test "foreach keeps nested item identity":
    check toJson(run("""
      first: #{n: 1}
      second: #{n: 2}
      seen: #[]
      foreach {item} #[first, second] [
        if [item.n = 1] [second.n: 9]
        seen: add seen item.n
      ]
      seen
    """)) == %[1, 9]

  test "mapping pairs read live values but reject size changes":
    for constructor in ["#{a: 1, b: 2}", "scope #{a: 1, b: 2}"]:
      check toJson(run("data: " & constructor & "\n" & """
        seen: #[]
        foreach {key, value} data [
          seen: add seen #[#[key, value]]
          data.b: 9
        ]
        #[seen, keys data]
      """)) == %*[[["a", 1], ["b", 9]], ["a", "b"]]
      expect ValueError:
        discard run("data: " & constructor & "; foreach {key} data [data.c: 3]")
      # Native iteration need not visit a replacement key.
      check toJson(run("data: " & constructor & "\n" & """
        foreach {key} data [if [has data 'b'] [~data.b; data.c: 3]]
        #[keys data, data.c]
      """)) == %*[["a", "c"], 3]

  test "foreach keeps destructuring failure timing and empty-input behavior":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check toJson(evaluator.run("""
      do [foreach {a, b} #[#[1, 2], 3] [emit 'row' a]]
    """))["status"] == %"`err`"
    check evaluator.effects.len == 1
    check toJson(evaluator.run("""
      do [foreach {a, b} #[#[1, 2], #[3]] [emit 'row' a]]
    """))["status"] == %"`err`"
    check evaluator.effects.len == 2
    for source in ["foreach {a, b, c} #{} [fail 'unexpected']",
                   "foreach {a, b} #[] [fail 'unexpected']",
                   "foreach {a} #[] [fail 'unexpected']"]:
      check evaluator.run(source).kind == vkNone
