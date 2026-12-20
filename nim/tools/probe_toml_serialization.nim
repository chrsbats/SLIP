import std/tables
import toml_serialization

let original = TomlValueRef(kind: TomlKind.Table, tableVal: TomlTableRef())
original.tableVal["text"] = TomlValueRef(kind: TomlKind.String,
  stringVal: "quote\"slash\\line\nnext '雪'")
original.tableVal["enabled"] = TomlValueRef(kind: TomlKind.Bool, boolVal: false)
original.tableVal["large"] = TomlValueRef(kind: TomlKind.Int, intVal: 9007199254740993)
original.tableVal["nested"] = TomlValueRef(kind: TomlKind.InlineTable,
  tableVal: TomlTableRef())
original.tableVal["nested"].tableVal["values"] = TomlValueRef(kind: TomlKind.Array,
  arrayVal: @[TomlValueRef(kind: TomlKind.Int, intVal: 1),
              TomlValueRef(kind: TomlKind.Int, intVal: 2)])
let printed = Toml.encode(original)
doAssert Toml.decode(printed, TomlValueRef) == original
stdout.write(printed)
