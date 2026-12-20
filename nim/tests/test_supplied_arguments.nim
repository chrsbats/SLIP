import std/[json, os, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

suite "borrowed supplied arguments and owned native calls":
  test "invoke accepts fixed arrays sequences slices and empty views":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let add = scopeGet(evaluator.root, "core-add")
    let fixed = [intValue(7), intValue(9)]
    check invoke(add, fixed, evaluator.scope).intVal == 16
    let sequence = @[intValue(7), intValue(9)]
    check invoke(add, sequence, evaluator.scope).intVal == 16
    let source = @[noneValue(), intValue(7), intValue(9), noneValue()]
    check invoke(add, source.toOpenArray(1, 2), evaluator.scope).intVal == 16
    let empty: array[0, SlipValue] = []
    let zero = nativeFunction("zero", 0, 0,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        intValue(7))
    check invoke(zero, empty, evaluator.scope).intVal == 7

  test "native functions retain owned arguments after the borrowed array changes":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var retained: seq[SlipValue]
    let remember = nativeFunction("remember", 1, 1,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        retained = args
        args[0])
    let original = listValue(@[intValue(7)])
    block:
      var supplied = [original]
      check invoke(remember, supplied, evaluator.scope).listVal == original.listVal
      supplied[0] = noneValue()
    check retained.len == 1 and retained[0].listVal == original.listVal
    retained[0].listVal.items[0] = intValue(9)
    check original.listVal.items[0].intVal == 9

  test "supplied values are owned before argument getters mutate the source":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var source = @[stringValue("before")]
    let collect = nativeFunction("collect", 2, 2,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        listValue(args))
    var stack = @[getterValue(proc(scope: ScopeRef): SlipValue =
      source[0] = stringValue("after")
      source.add(stringValue("extra"))
      intValue(2))]
    let value = invoke(collect, source.toOpenArray(0, 0), evaluator.scope, stack)
    check toJson(value) == %*["before", 2]
    check toJson(listValue(source)) == %["after", "extra"]
    check stack.len == 0

  test "a supplied view may share backing storage with the working stack":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let collect = nativeFunction("collect", 2, 2,
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        listValue(args))
    let boundary = pipeValue(scopeGet(evaluator.root, "add"))
    var stack = @[intValue(9), boundary, intValue(7)]
    let value = invoke(collect, stack.toOpenArray(2, 2), evaluator.scope, stack)
    check toJson(value) == %[7, 7]
    check stack.pop().pipeVal == boundary.pipeVal
    check toJson(listValue(stack)) == %[9]

  test "lazy readers own supplied values and leave getter data unexecuted":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var retained: seq[SlipValue]
    var reads = 0
    let value = getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      intValue(7))
    let remember = lazyFunction("remember",
      proc(args: seq[SlipValue]; scope: ScopeRef; stack: var seq[SlipValue]): SlipValue =
        retained = args
        args[0])
    block:
      var supplied = [value]
      check invoke(remember, supplied, evaluator.scope).getVal == value.getVal
      supplied[0] = noneValue()
    check retained.len == 1 and retained[0].getVal == value.getVal
    check reads == 0
    check read(retained[0], evaluator.scope).intVal == 7
    check reads == 1

  test "nested callbacks and pipelines preserve ordinary calls and identities":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check toJson(evaluator.run("""
      shared: scope #{n: 7}
      keep: fn {value} [return value]
      identities: #[shared, shared] |map keep
      increment: fn {n} [n + 1]
      positive: fn {n} [n > 0]
      #[identities[0] = shared, identities[1] = shared,
        #[1, 2] |map increment, #[-1, 2, 3] |filter positive,
        reduce core-add 0 #[1, 2, 3], core-add (core-add 1 2) (core-add 3 4)]
    """)) == %*[true, true, [2, 3], [2, 3], 6, 10]
