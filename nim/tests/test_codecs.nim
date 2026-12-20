import std/[json, os, strutils, unittest]
import slip_nim
import slip_nim/codecs

const root = currentSourcePath().parentDir.parentDir.parentDir
let parser = loadSlipParser(root)

suite "native codec boundaries":
  test "JSON and YAML round trip strings booleans nested data and native integers":
    for format in ["json", "yaml"]:
      for quoted in ["'" & format & "'", "`" & format & "`"]:
        let evaluator = newEvaluator(parser, backgroundIO = false)
        check toJson(evaluator.run("""
          data: #{name: "雪", enabled: false, values: #[1, 2],
                  text: 'quote"slash\\line\nnext', large: 9007199254740993,
                  numeric-string: 'true', missing: none, fraction: -0.0}
          text: to """ & quoted & """ data
          #[type-of text = `string`, (from """ & quoted & """ text) = data]
        """)) == %[true, true]

  test "YAML 1.2 and public best-effort decoding preserve explicit fallback policy":
    check toJson(newEvaluator(parser, backgroundIO = false).run("""
      #[from `yaml` 'flag: on\nother: off\nenabled: true',
        from `json` 'a: 1', from `yaml` '[broken', from `json` '[broken']
    """)) == %*[{"flag": "on", "other": "off", "enabled": true}, {"a": 1}, "[broken", "[broken"]
    expect JsonParsingError: discard decodeStructured("json", "a: 1")
    expect CatchableError: discard decodeStructured("yaml", "[broken")

  test "TOML uses the native library for ordinary tables nested values and decoding errors":
    for format in ["'toml'", "`toml`"]:
      check toJson(newEvaluator(parser, backgroundIO = false).run("""
        data: #{name: "雪", enabled: false, values: #[1, 2], nested: #{n: 9007199254740993}}
        (from """ & format & """ (to """ & format & """ data)) = data
      """)) == %true
    check newEvaluator(parser, backgroundIO = false).run("from `toml` '[broken'").strVal == "[broken"

  test "formatted effects preserve structured and ordinary message forms":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    discard evaluator.run("""
      data: #{hp: 120, names: #["雪"]}
      emit #['self', 'others'] data
      emit 'stdout' `json` data
      emit 'audit' 'yaml' data
      emit 'debug' 'hello' 42
    """)
    let effects = evaluator.effects
    let structured = dictGet(effects[0].dictVal, stringValue("message"))
    check structured.dictVal == scopeGet(evaluator.scope, "data").dictVal
    check valueEqual(decodeStructured("json", dictGet(effects[1].dictVal, stringValue("message")).strVal), structured)
    check valueEqual(decodeStructured("yaml", dictGet(effects[2].dictVal, stringValue("message")).strVal), structured)
    check "hp: 120" in metaGet(effects[2].dictVal, "message").strVal
    check dictGet(effects[3].dictVal, stringValue("message")).strVal == "hello 42"

  test "serialization rejects functions unsupported formats and circular JSON":
    let evaluator = newEvaluator(parser, backgroundIO = false)
    for source in ["to `unsupported` #{}", "from `unsupported` 'text'",
                   "to `json` (fn {x} [x])", "to `yaml` (fn {x} [x])"]:
      expect ValueError: discard evaluator.run(source)
    let cyclic = listValue()
    cyclic.listVal.items.add(cyclic)
    expect ValueError: discard serializeValue("json", cyclic)

  test "YAML retains binary values scalar keys and shared aliases":
    let value = dictValue()
    dictSet(value.dictVal, intValue(7), bytesValue("\0\xff"))
    let restored = decodeStructured("yaml", serializeValue("yaml", value))
    check valueEqual(value, restored)
    let shared = decodeStructured("yaml", "a: &item [1, 2]\nb: *item")
    check dictGet(shared.dictVal, stringValue("a")).listVal == dictGet(shared.dictVal, stringValue("b")).listVal

  test "invalid native YAML alias graphs fail at the codec boundary":
    # NimYAML 2.2.1 loses this tagged cyclic alias; do not repair its graph.
    expect ValueError:
      discard decodeStructured("yaml", "%TAG !n! tag:nimyaml.org,2016:\n--- !!seq &a\n[\n  *a\n]\n")
