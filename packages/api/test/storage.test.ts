import assert from 'node:assert/strict'
import { once } from 'node:events'
import { type IncomingMessage, type ServerResponse, createServer } from 'node:http'
import type { AddressInfo } from 'node:net'
import { after, before, beforeEach, describe, it } from 'node:test'
import type { Logger } from '../src/infra/logger.js'
import { createStorage } from '../src/infra/storage.js'

// What decides whether storage works in production is which REST operations the
// real SDK sends, and neither the typechecker nor Azurite can see that: Azurite
// is only ever addressed with an account key, which is allowed everything. So
// the SDK runs here against a stub that enforces the one rule that matters — a
// container-scoped SAS gets List Blobs and blob operations, and a 403 for
// anything addressed to the container itself.

const CONTAINER = 'attachments'
const SIGNATURE = 'c2lnbmF0dXJl'

/** Requests seen, as "METHOD create|properties|list|blob". */
let seen: string[] = []
/** Whether the container exists, for the account-key cases. */
let containerExists = false

function operationOf(req: IncomingMessage, url: URL): string {
  if (url.searchParams.get('restype') !== 'container') return 'blob'
  if (url.searchParams.get('comp') === 'list') return 'list'
  return req.method === 'PUT' ? 'create' : 'properties'
}

function fail(res: ServerResponse, status: number, code: string): void {
  res.writeHead(status, { 'content-type': 'application/xml', 'x-ms-error-code': code })
  res.end(`<?xml version="1.0"?><Error><Code>${code}</Code><Message>stub</Message></Error>`)
}

const server = createServer((req, res) => {
  const url = new URL(req.url ?? '/', 'http://stub')
  const operation = operationOf(req, url)
  seen.push(`${req.method} ${operation}`)
  req.resume()

  const isSas = url.searchParams.has('sig')
  if (isSas && (operation === 'create' || operation === 'properties')) {
    return fail(res, 403, 'AuthorizationFailure')
  }
  if (operation === 'create') {
    if (containerExists) return fail(res, 409, 'ContainerAlreadyExists')
    containerExists = true
    res.writeHead(201).end()
    return
  }
  if (!containerExists) return fail(res, 404, 'ContainerNotFound')
  if (operation === 'list') {
    res.writeHead(200, { 'content-type': 'application/xml' })
    res.end(
      `<?xml version="1.0"?><EnumerationResults ContainerName="${CONTAINER}"><Blobs /><NextMarker /></EnumerationResults>`,
    )
    return
  }
  res.writeHead(operation === 'properties' ? 200 : 201).end()
})

let endpoint = ''
before(async () => {
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  endpoint = `http://127.0.0.1:${(server.address() as AddressInfo).port}/account`
})
after(() => {
  server.close()
  server.closeAllConnections()
})
beforeEach(() => {
  seen = []
  containerExists = false
})

/** Records messages: "available" at startup is a claim, and it is asserted. */
function recordingLogger(): { log: Logger; messages: string[] } {
  const messages: string[] = []
  const record = (_fields: unknown, message: string): void => {
    messages.push(message)
  }
  return { log: { info: record, warn: record, error: record } as unknown as Logger, messages }
}

const withSas = () => ({
  AZURE_STORAGE_CONNECTION_STRING: `BlobEndpoint=${endpoint};SharedAccessSignature=sv=2022-11-02&sr=c&sp=racwdl&sig=${SIGNATURE}`,
  AZURE_STORAGE_CONTAINER: CONTAINER,
})
const withAccountKey = () => ({
  AZURE_STORAGE_CONNECTION_STRING: `DefaultEndpointsProtocol=http;AccountName=account;AccountKey=${SIGNATURE};BlobEndpoint=${endpoint}`,
  AZURE_STORAGE_CONTAINER: CONTAINER,
})

describe('createStorage with a container-scoped SAS', () => {
  it('reports ready without a single container-level operation', async () => {
    containerExists = true
    const { log, messages } = recordingLogger()

    const storage = await createStorage(withSas(), log)

    assert.equal(await storage.ping(), true)
    assert.deepEqual(messages, ['Attachment container available'])
    assert.deepEqual(new Set(seen), new Set(['GET list']))
  })

  it('uploads without trying to create the container first', async () => {
    containerExists = true
    const storage = await createStorage(withSas(), recordingLogger().log)
    seen = []

    await storage.upload('a.txt', Buffer.from('hello'), 'text/plain')

    assert.deepEqual(seen, ['PUT blob'])
  })

  it('reports not ready when the container is missing, and never tries to create it', async () => {
    const { log, messages } = recordingLogger()

    const storage = await createStorage(withSas(), log)

    assert.equal(await storage.ping(), false)
    assert.ok(messages.every((message) => !message.includes('available')))
    assert.ok(!seen.includes('PUT create'))
  })
})

describe('createStorage with an account key', () => {
  it('creates the container, once', async () => {
    const storage = await createStorage(withAccountKey(), recordingLogger().log)

    assert.equal(await storage.ping(), true)
    await storage.upload('a.txt', Buffer.from('hello'), 'text/plain')

    assert.equal(seen.filter((entry) => entry === 'PUT create').length, 1)
  })

  it('recreates a container that disappears while the API is running', async () => {
    const storage = await createStorage(withAccountKey(), recordingLogger().log)
    containerExists = false // the Azurite volume was wiped

    assert.equal(await storage.ping(), false)
    assert.equal(await storage.ping(), true)
  })
})
