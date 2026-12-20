import std/[json, os, unittest]
import slip_nim

let parser = loadSlipParser(currentSourcePath().parentDir.parentDir.parentDir)

proc run(source: string): SlipValue = newEvaluator(parser, backgroundIO = false).run(source)

suite "native query mutations and collection helpers":
  test "pluck and filter reads compose into a flat result":
    check toJson(run("""
      players: #[#{hp: 75}, #{hp: 45}, #{hp: 30}]
      #[players.hp[< 50], players[.hp < 50].hp]
    """)) == %*[[45, 30], [45, 30]]

  test "scalar filters retain their original computed target":
    check toJson(run("""
      rows: #[10, 90]
      index: 0
      selected: rows[index][< 50]
      changed: rows[index][< 50]: + 5
      #[selected, changed, rows]
    """)) == %*[[10], [15], [15, 90]]

  test "query reads never fetch an already-read prefix again":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    var reads = 0
    scopeSet(evaluator.scope, "scalar", getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      intValue(10)))
    check toJson(evaluator.run("scalar[< 50][> 0]")) == %[10]
    check reads == 1
    let rows = listValue(@[fromJson(%*{"n": 1}), fromJson(%*{"n": 9})])
    let host = HostAccess()
    host.read = proc(key: SlipValue): SlipValue =
      doAssert key.strVal == "rows"
      inc reads
      rows
    scopeSet(evaluator.scope, "obj", opaqueValue(host))
    check toJson(evaluator.run("obj.rows[.n < 5].n: + 1")) == %[2]
    check reads == 2
    check toJson(rows) == %*[{"n": 2}, {"n": 9}]

  test "plucked scalar filters retain each value that satisfied the predicate":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let row = scopeValue()
    var reads = 0
    scopeSet(row.scopeVal, "n", getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      intValue(reads * 10)))
    scopeSet(evaluator.scope, "rows", listValue(@[row]))
    check toJson(evaluator.run("rows.n[< 15][> 0]")) == %[10]
    check reads == 1
    let item = getterValue(proc(scope: ScopeRef): SlipValue =
      inc reads
      intValue(reads * 10))
    scopeSet(evaluator.scope, "rows", listValue(@[item]))
    for source in ["rows[< 15]", "rows[< 15][> 0]"]:
      reads = 0
      check toJson(evaluator.run(source)) == %[10]
      check reads == 1

  test "computed field names use the same once-only pluck boundary":
    check toJson(run("""
      state: scope #{calls: 0}
      field: fn {} [state.calls: + 1; 'n']
      rows: #[#{n: 1}, #{n: 2}]
      before: rows[(field)]
      changed: rows[(field)]: + 10
      removed: (~rows[(field)])
      #[before, changed, removed, rows, state.calls]
    """)) == %*[[1, 2], [11, 12], 11, [{}, {}], 3]

  test "filter then pluck updates the original objects in source order":
    check toJson(run("""
      players: #[#{hp: 75}, #{hp: 45}, #{hp: 30}]
      changed: players[.hp < 50].hp: + 10
      #[changed, players.hp]
    """)) == %*[[55, 40], [75, 55, 40]]

  test "pluck then filter has the same mutation semantics":
    check toJson(run("""
      players: #[#{hp: 75}, #{hp: 45}, #{hp: 30}]
      changed: players.hp[< 50]: 50
      #[changed, players.hp]
    """)) == %*[[50, 50], [75, 50, 50]]

  test "elementwise assignments validate length before any writes":
    check toJson(run("""
      rows: #[#{n: 1}, #{n: 2}]
      failed: do [rows.n: #[7, 8, 9]]
      before: rows.n
      rows.n: #[7, 9]
      #[failed.status, before, rows.n]
    """)) == %*["`err`", [1, 2], [7, 9]]

  test "query keys bounds and ordinary RHS values execute once":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check toJson(evaluator.run("""
      state: scope #{calls: 0}
      probe: fn {value} [state.calls: + 1; return value]
      groups: #[#[#{n: 1}, #{n: 2}], #[#{n: 3}, #{n: 4}]]
      groups[(probe 0)][(probe 0):(probe 2)].n: (probe #[7, 9])
      #[state.calls, groups[0].n, groups[1].n]
    """)) == %*[4, [7, 9], [3, 4]]

  test "bounds run per receiver, computed key and RHS run once":
    check toJson(run("""
      state: scope #{calls: 0}
      probe: fn {value} [state.calls: + 1; return value]
      groups: #[#{rows: #[#{n: 1}, #{n: 2}]}, #{rows: #[#{n: 3}, #{n: 4}]}]
      groups.rows[(probe 0):(probe 2)].(probe 'n'): (probe #[7, 8, 9, 10])
      #[state.calls, groups.rows.n]
    """)) == %*[6, [7, 8, 9, 10]]

  test "pipe updates evaluate arguments once per target in source order":
    check toJson(run("""
      state: scope #{calls: 0}
      bump: fn {} [state.calls: + 1; return state.calls]
      rows: #[#{n: 1}, #{n: 2}]
      first: rows.n: + (bump)
      second: rows.n: * 2 + 1
      #[first, second, state.calls]
    """)) == %*[[2, 4], [5, 9], 2]

  test "empty selections do not evaluate the RHS":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check toJson(evaluator.run("""
      rows: #[1, 2]
      changed: rows[> 9]: (emit 'unexpected' 7)
      #[changed, rows]
    """)) == %*[[], [1, 2]]
    check evaluator.effects.len == 0

  test "query RHS mutation does not reselect the targets":
    check toJson(run("""
      rows: #[#{n: 1}, #{n: 2}, #{n: 3}]
      replacement: fn {} [rows[0].n: 100; #[7, 9]]
      rows[.n < 3].n: (replacement)
      rows.n
    """)) == %[7, 9, 3]

  test "explicit query setters broadcast an already-produced list value":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let values = evaluator.run("""
      rows: #[#{n: none}, #{n: none}]
      value: #[7, 9]
      call 'rows.n:' #[value]
      rows.n
    """)
    check values.listVal.items[0].listVal == values.listVal.items[1].listVal
    check toJson(values) == %*[[7, 9], [7, 9]]

  test "explicit setters replace callable data without wrapping or method merging":
    check toJson(run("""
      rows: #[#{f: fn {n} [n]}, #{f: none}]
      incoming: #[fn {} [7]]
      call 'rows.f:' incoming
      call 'saved:' incoming
      #[(core-function `rows[0].f`) = incoming[0],
        (core-function `rows[1].f`) = incoming[0],
        (core-function `saved`) = incoming[0], rows[0].f]
    """)) == %*[true, true, true, 7]

  test "final slices replace grow shrink and delete as native sequence regions":
    check toJson(run("""
      xs: #[1, 2, 3, 4, 5]
      xs[1:4]: #[20, 30]
      shorter: copy xs
      xs[1:2]: #[7, 8, 9]
      larger: copy xs
      removed: (~xs[1:4])
      #[shorter, larger, removed, xs]
    """)) == %*[[1, 20, 30, 5], [1, 7, 8, 9, 30, 5], [7, 8, 9], [1, 30, 5]]

  test "empty negative and piped final slices keep native region semantics":
    check toJson(run("""
      xs: #[1, 2, 3, 4]
      xs[-3:-1]: |reverse
      xs[1:1]: #[7]
      empty: (~xs[2:2])
      #[xs, empty, xs[-2:]]
    """)) == %*[[1, 7, 3, 2, 4], [], [2, 4]]
    for source in ["xs: #[1]; xs[:]: 7", "s: 'abc'; s[0:1]: #[]",
                   "s: 'abc'; ~s[0:1]", "xs: #[1]; xs[2:3]: #[]"]:
      check toJson(run("do [" & source & "]"))["status"] == %"`err`"

  test "nonfinal slices retain original field targets":
    check toJson(run("""
      rows: #[#{n: 1}, #{n: 2}, #{n: 3}]
      rows[1:3].n: #[7, 9]
      rows.n
    """)) == %[1, 7, 9]

  test "query deletion uses original sequence indexes and preserves ancestors":
    check toJson(run("""
      xs: #[0, 1, 2, 3, 4, 5]
      removed: (~xs[> 1])
      rows: #[#{n: 1}, #{n: 2}]
      ~rows.n
      #[removed, xs, rows]
    """)) == %*[2, [0, 1], [{}, {}]]

  test "deletion metadata executes once for all addressed entries":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    check evaluator.run("""
      rows: #[#{n: 1}, #{n: 2}]
      ~rows.n#(emit 'audit' 'deleted')
    """).intVal == 1
    check evaluator.effects.len == 1
    check toJson(evaluator.effects[0])["message"] == %"deleted"

  test "metadata retains preparation captures and caller-owned effects":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("""
      operation: core-function `core-add`
      remove: fn {rows} [~rows.n#(note: operation 10 3; emit 'audit' note)]
      operation: core-function `core-sub`
    """)
    let function = scopeGet(evaluator.scope, "remove")
    function.funcVal.methods[0].code.nodes.setLen(0)
    evaluator.parser = SlipParser()
    for _ in 0 ..< 2:
      let rows = fromJson(%*[{"n": 1}, {"n": 2}])
      check invoke(function, @[rows], evaluator.scope).intVal == 1
      check toJson(rows) == %*[{}, {}]
    check evaluator.effects.len == 2
    check toJson(evaluator.effects[0])["message"] == %13
    check not scopeHas(evaluator.scope, "note")

  test "prepared selections retain captured predicates and live input containers":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("""
      select: core-function `core-lt`
      change: fn {rows} [rows[select .n 3].n: + 10]
      select: core-function `core-gt`
    """)
    check toJson(evaluator.run("change #[#{n: 1}, #{n: 4}]")) == %[11]
    check toJson(evaluator.run("change #[#{n: 2}, #{n: 5}]")) == %[12]

  test "relative setters and identity protections retain their targets":
    check toJson(run("""
      object: scope #{n: 1}
      run-with [./n: 7] object
      rejected: do [object::n: 9]
      #[object.n, rejected.status]
    """)) == %*[7, "`err`"]
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let item = dictValue()
    scopeSet(evaluator.scope, ".", item)
    check evaluator.run(".added: 7").intVal == 7
    check dictGet(item.dictVal, stringValue("added")).intVal == 7

  test "Scope enumeration is local and update copy zip sort use native values":
    check toJson(run("""
      Base: scope #{inherited: 1}
      child: create Base [local: 2]
      before: #[keys child, values child, items child]
      copied: copy child
      update copied #{local: 7, added: 9}
      #[before, child.local, copied.local, copied.inherited,
        sort #[3, 1, 2], zip #[1, 2] #['a', 'b', 'c']]
    """)) == %*[[["local"], [2], [["local", 2]]], 2, 7, 1,
                 [1, 2, 3], [[1, "a"], [2, "b"]]]

  test "copy detaches outer containers and keeps nested data and prototypes shared":
    check toJson(run("""
      Base: scope #{inherited: 1}
      original: create Base [nested: #{n: 2}]
      copied: copy original
      copied.nested.n: 7
      copied.local: 9
      xs: #[#{n: 1}, 2]
      ys: copy xs
      ys[0].n: 3
      ys[1]: 4
      data: #{n: 1}
      detached: copy data
      update detached #{n: 9}
      #[original.nested.n, has original 'local', copied |is-a Base,
        xs, ys, data.n, detached.n, sort #['z', 'a']]
    """)) == %*[7, false, true, [{"n": 3}, 2], [{"n": 3}, 4], 1, 9, ["a", "z"]]

  test "mapping helpers retain native key types and referenced values":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    let data = dictValue()
    let reference = listValue(@[intValue(7)])
    for key in [intValue(1), boolValue(false), noneValue(), reference]:
      dictSet(data.dictVal, key, reference)
    scopeSet(evaluator.scope, "data", data)
    let keys = evaluator.run("keys data")
    check keys.listVal.items[0].kind == vkInt
    check keys.listVal.items[1].kind == vkBool
    check keys.listVal.items[2].kind == vkNone
    check keys.listVal.items[3].listVal == reference.listVal
    let copied = evaluator.run("copy data")
    check copied.dictVal != data.dictVal
    check dictGet(copied.dictVal, reference).listVal == reference.listVal
    check evaluator.run("(items data)[3][0]").listVal == reference.listVal
    check evaluator.run("(values data)[0]").listVal == reference.listVal

  test "update replaces values without extending generic methods":
    check toJson(run("""
      target: scope #{f: fn {n: `int`} [1]}
      patch: #{f: fn {n: `string`} [2]}
      returned: update target patch
      rejected: do [target.f 7]
      #[returned = target, (core-function `target.f`) = (core-function `patch.f`),
        rejected.status, target.f 'value']
    """)) == %*[true, true, "`err`", 2]
