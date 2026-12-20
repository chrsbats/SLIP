import std/[httpclient, os]
import slip_nim

proc main() =
  let url = commandLineParams()[0]
  let client = newHttpClient(timeout = 7000, headers = newHttpHeaders({"X-Session": "borrowed"}))
  defer: client.close()
  let evaluator = newEvaluator(httpClient = client)
  doAssert evaluator.run(url & "/ping").strVal == "pong"
  doAssert evaluator.run(url & "/ping#(timeout: 1)").strVal == "pong"
  doAssert client.timeout == 7000
  doAssert evaluator.resources.httpClient == client
  evaluator.close()
  doAssert client.getContent(url & "/ping") == "pong"
main()
