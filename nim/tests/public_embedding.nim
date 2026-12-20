import std/[json, os]
import slip_nim

proc main() =
  let runner = newEvaluator()
  defer: runner.close()
  let module = runner.importPublicModule("file://" & commandLineParams()[0])
  let schema = module.jsonSchema(["actor"])
  let commands = module.commandsSchema(["actor"])
  let command = module.jsonCommandFromSource("take 'key'", ["actor"])
  runner.parser = SlipParser()
  let execution = module.runJsonCommand(command, fromJson(%*{"actor": "person"}))
  doAssert execution.status == "ok", execution.errorMessage
  stdout.writeLine($(%*{"schema": schema, "commands-schema": commands,
    "command": command, "value": toJson(execution.value)}))
main()
