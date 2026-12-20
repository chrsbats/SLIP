import std/[json, math, tables, uri]
import chronos
import chronos/threadsync
import chronos/apps/http/httpclient as transport
when defined(posix): import chronos/selectors2
when defined(windows): import std/winlean
import ./[core, http_cookies, http_io, value]
when defined(slipTestJobs):
  import std/os
  var submissions* {.threadvar.}: int

type
  IOOperation* = proc(arguments: JsonNode): Future[JsonNode] {.nimcall, gcsafe, raises: [CatchableError].}
  IOFunction = ref object of AsyncOperation
    operation: IOOperation
  JobFuture* = Future[SlipValue]
  CommandKind = enum httpJob, nativeJob, cancelJob, stopWorker
  Command = object
    kind: CommandKind
    id: int
    request: HttpRequest
    operation: IOOperation
    arguments: string
  CompletionKind = enum ready, httpResult, nativeResult, cancelledResult, failedResult, workerError
  Completion = object
    kind: CompletionKind
    id: int
    reply: HttpReply
    payload, message: string
  SharedWorker = object
    commands: ptr Channel[Command]
    completions: ptr Channel[Completion]
    wakeWorker, wakeHost: ThreadSignalPtr
  Pending = object
    future: JobFuture
    request: HttpRequest
    cancelSent: bool
  IOWorker* = ref object
    thread: Thread[SharedWorker]
    shared: SharedWorker
    pending: Table[int, Pending]
    delivery: Future[void]
    nextId, ownerThread: int
    closed*: bool
    error: string

const maxActive = 32
const maxPending = 128

proc ioFunction*(operation: IOOperation): SlipValue =
  if operation == nil: raise newException(ValueError, "Expected a native async operation")
  opaqueValue(IOFunction(operation: operation))

proc ioOperation*(value: SlipValue): IOOperation =
  if value.kind != vkOpaque or not (value.opaqueVal of IOFunction):
    raise newException(ValueError, "I/O jobs require a native async operation; SLIP tasks are deferred")
  IOFunction(value.opaqueVal).operation

proc post(shared: SharedWorker; completion: Completion) {.gcsafe.} =
  shared.completions[].send(completion)
  discard shared.wakeHost.fireSync()

proc exchange(session: HttpSessionRef; cookies: CookieStore;
              prepared: HttpRequest): Future[HttpReply] {.async.} =
  let verb = case $prepared.verb
    of "PUT": MethodPut
    of "POST": MethodPost
    of "DELETE": MethodDelete
    else: MethodGet
  var request: HttpClientRequestRef
  var response: HttpClientResponseRef
  var url = prepared.url
  var methodValue = verb
  var body = prepared.body
  try:
    for redirect in 0 .. session.maxRedirections:
      let headers = cookies.requestHeaders(url, prepared.headers)
      let address = transport.getHttpAddress(parseUri(url))
      if address.isErr: raise newException(ValueError, $address.error)
      request = HttpClientRequestRef.new(session, address.get, meth = methodValue,
        headers = headers, body = body.toOpenArrayByte(0, body.high))
      response = await request.send()
      let headersReceived = response.headers.toList()
      cookies.storeCookies(url, headersReceived)
      if response.status in [301, 302, 303, 307, 308] and "location" in response.headers:
        if redirect == session.maxRedirections: raise newException(ValueError, "Maximum HTTP redirects exceeded")
        let next = session.redirect(request.address, parseUri(response.headers.getString("location")))
        if next.isErr: raise newException(ValueError, $next.error)
        url = $(parseUri(url).combine(parseUri(response.headers.getString("location"))))
        if response.status == 303 or (response.status in [301, 302] and methodValue == MethodPost):
          methodValue = MethodGet
          body = ""
        discard await response.consumeBody()
        await response.closeWait()
        response = nil
        await request.closeWait()
        request = nil
        continue
      let bytes = await response.getBodyBytes()
      var text = newString(bytes.len)
      for i, byte in bytes: text[i] = char(byte)
      return HttpReply(status: response.status, body: text, headers: headersReceived)
  finally:
    if response != nil: await noCancel(response.closeWait())
    if request != nil: await noCancel(request.closeWait())

proc requestHttp(session: HttpSessionRef; cookies: CookieStore;
                 request: HttpRequest): Future[HttpReply] {.async.} =
  for attempt in 0 .. request.retries:
    try:
      let timeout = if request.timeout >= 0: request.timeout else: 10000
      return await exchange(session, cookies, request).wait(timeout.milliseconds)
    except CancelledError: raise
    except CatchableError as error:
      if attempt == request.retries: return HttpReply(failure: error.msg)
      await sleepAsync(int(request.backoff * pow(2.0, attempt.float) * 1000).milliseconds)

proc runJob(shared: SharedWorker; command: Command; session: HttpSessionRef;
            cookies: CookieStore; slots: AsyncSemaphore): Future[void] {.async.} =
  var acquired = false
  var completion = Completion(id: command.id)
  try:
    await slots.acquire()
    acquired = true
    if command.kind == httpJob:
      completion.kind = httpResult
      completion.reply = await requestHttp(session, cookies, command.request)
    else:
      completion.kind = nativeResult
      completion.payload = $(await command.operation(parseJson(command.arguments)))
  except CancelledError: completion.kind = cancelledResult
  except CatchableError as error:
    completion.kind = failedResult
    completion.message = error.msg
  finally:
    if acquired: slots.release()
  shared.post(completion)

proc serve(shared: SharedWorker): Future[void] {.async.} =
  when defined(slipTestJobs):
    if getEnv("SLIP_FAIL_START") == "client": raise newException(ValueError, "client startup failed")
  # Chronos 4.4 retains its historical flag name for persistent connections.
  let session = HttpSessionRef.new(flags = {HttpClientFlag.Http11Pipeline}, maxConnections = maxActive)
  let cookies = CookieStore()
  let slots = newAsyncSemaphore(maxActive)
  var tasks: Table[int, Future[void]]
  shared.post(Completion(kind: ready))
  try:
    var stopping = false
    while not stopping:
      await shared.wakeWorker.wait()
      while true:
        let message = shared.commands[].tryRecv()
        if not message.dataAvailable: break
        let command = message.msg
        case command.kind
        of stopWorker:
          stopping = true
          break
        of cancelJob:
          let task = tasks.getOrDefault(command.id)
          if task != nil: task.cancelSoon()
        of httpJob, nativeJob:
          let task = runJob(shared, command, session, cookies, slots)
          tasks[command.id] = task
          # Each callback owns one ID, rather than a reused receive-loop variable.
          proc removeTask(id: int; task: Future[void]) =
            task.addCallback(proc(_: pointer) {.gcsafe, raises: [].} = tasks.del(id))
          removeTask(command.id, task)
  finally:
    var pending: seq[Future[void]]
    for task in tasks.values: pending.add(task)
    await noCancel(cancelAndWait(pending))
    await noCancel(session.closeWait())

proc workerMain(shared: SharedWorker) {.thread.} =
  try:
    when defined(slipTestJobs):
      if getEnv("SLIP_FAIL_START") == "loop": raise newException(ValueError, "loop startup failed")
    waitFor serve(shared)
  except CatchableError as error: shared.post(Completion(kind: workerError, message: error.msg))
  finally:
    when defined(posix): getThreadDispatcher().getIoHandler().close()
    when defined(windows): discard closeHandle(getThreadDispatcher().getIoHandler())

proc checkHost(worker: IOWorker) =
  if getThreadId() != worker.ownerThread:
    raise newException(ValueError, "This operation belongs to the host thread")

proc pollIO*(worker: IOWorker) {.raises: [CatchableError].} =
  worker.checkHost()
  if worker.shared.completions == nil: raise newException(ValueError, "I/O worker is closed")
  while true:
    let message = worker.shared.completions[].tryRecv()
    if not message.dataAvailable: break
    let completion = message.msg
    if completion.kind == workerError:
      worker.error = completion.message
      for pending in worker.pending.values:
        if not pending.future.finished: pending.future.fail(newException(ValueError, completion.message))
      worker.pending.clear()
      continue
    let pending = worker.pending.getOrDefault(completion.id)
    if pending.future == nil: continue
    worker.pending.del(completion.id)
    if pending.future.finished: continue
    try:
      case completion.kind
      of httpResult: pending.future.complete(finishHttp(pending.request, completion.reply))
      of nativeResult: pending.future.complete(fromJson(parseJson(completion.payload)))
      of cancelledResult: pending.future.cancelAndSchedule()
      of failedResult: pending.future.fail(newException(ValueError, completion.message))
      of ready, workerError: discard
    except CatchableError as error: pending.future.fail(error)

proc deliver(worker: IOWorker): Future[void] {.async.} =
  try:
    while not worker.closed:
      await worker.shared.wakeHost.wait()
      # This bridge runs only on its owning host thread. Codec callbacks stay here.
      {.cast(gcsafe).}:
        worker.pollIO()
  except CancelledError: discard

proc dispose(shared: SharedWorker) =
  while shared.commands[].tryRecv().dataAvailable: discard
  while shared.completions[].tryRecv().dataAvailable: discard
  shared.commands[].close()
  shared.completions[].close()
  deallocShared(shared.commands)
  deallocShared(shared.completions)
  discard shared.wakeWorker.close()
  discard shared.wakeHost.close()

proc newIOWorker*(): IOWorker =
  let workerSignal = ThreadSignalPtr.new()
  if workerSignal.isErr: raise newException(ValueError, workerSignal.error)
  let hostSignal = ThreadSignalPtr.new()
  if hostSignal.isErr:
    discard workerSignal.get.close()
    raise newException(ValueError, hostSignal.error)
  let shared = SharedWorker(
    commands: cast[ptr Channel[Command]](allocShared0(sizeof(Channel[Command]))),
    completions: cast[ptr Channel[Completion]](allocShared0(sizeof(Channel[Completion]))),
    wakeWorker: workerSignal.get, wakeHost: hostSignal.get)
  shared.commands[].open(maxPending * 2 + 1)
  shared.completions[].open(maxPending + 2)
  result = IOWorker(shared: shared, ownerThread: getThreadId())
  try: createThread(result.thread, workerMain, shared)
  except CatchableError:
    shared.dispose()
    raise
  let started = shared.completions[].recv()
  if started.kind != ready:
    joinThread(result.thread)
    shared.dispose()
    raise newException(ValueError, started.message)
  result.delivery = deliver(result)

proc submit(worker: IOWorker; command: Command): JobFuture =
  when defined(slipTestJobs): inc submissions
  worker.checkHost()
  if worker.closed: raise newException(ValueError, "I/O worker is closed")
  worker.pollIO()
  if worker.error.len > 0: raise newException(ValueError, worker.error)
  if worker.pending.len >= maxPending: raise newException(ValueError, "I/O job queue is full")
  inc worker.nextId
  let id = worker.nextId
  var message = command
  message.id = id
  result = newFuture[SlipValue]("slip.io", {FutureFlag.OwnCancelSchedule})
  worker.pending[id] = Pending(future: result, request: command.request)
  result.cancelCallback = proc(_: pointer) {.gcsafe, raises: [].} =
    var pending = worker.pending.getOrDefault(id)
    if not worker.closed and pending.future != nil and not pending.cancelSent:
      pending.cancelSent = true
      worker.pending[id] = pending
      worker.shared.commands[].send(Command(kind: cancelJob, id: id))
      discard worker.shared.wakeWorker.fireSync()
  worker.shared.commands[].send(message)
  let sent = worker.shared.wakeWorker.fireSync()
  if sent.isErr:
    worker.pending.del(id)
    result.fail(newException(ValueError, sent.error))

proc submitHttp*(worker: IOWorker; request: HttpRequest): JobFuture =
  worker.submit(Command(kind: httpJob, request: request))

proc submitNative*(worker: IOWorker; operation: IOOperation; arguments: JsonNode): JobFuture =
  if operation == nil: raise newException(ValueError, "Expected a native async operation")
  worker.submit(Command(kind: nativeJob, operation: operation, arguments: $arguments))

proc jobResult*(future: JobFuture): SlipValue =
  if future == nil: raise newException(ValueError, "Expected an I/O Future")
  if not future.finished: raise newException(ValueError, "I/O job is not complete")
  if future.failed or future.cancelled:
    let error = future.readError()
    if error.parent of SourceTrace: error.parent = error.parent.parent
  future.read()

proc waitResult*(worker: IOWorker; future: JobFuture): SlipValue =
  worker.checkHost()
  while not future.finished:
    worker.pollIO()
    if future.finished: break
    let signalled = worker.shared.wakeHost.waitSync()
    if signalled.isErr: raise newException(ValueError, signalled.error)
  jobResult(future)

proc close*(worker: IOWorker) =
  worker.checkHost()
  if worker.closed: return
  worker.closed = true
  worker.shared.commands[].send(Command(kind: stopWorker))
  discard worker.shared.wakeWorker.fireSync()
  joinThread(worker.thread)
  waitFor worker.delivery.cancelAndWait()
  worker.pollIO()
  for pending in worker.pending.values:
    if not pending.future.finished: pending.future.cancelAndSchedule()
  worker.pending.clear()
  worker.shared.dispose()
  worker.shared = default(SharedWorker)
  if worker.error.len > 0: raise newException(ValueError, worker.error)
