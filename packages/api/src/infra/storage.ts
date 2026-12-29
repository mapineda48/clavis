import { BlobServiceClient, StorageSharedKeyCredential } from '@azure/storage-blob'
import type { AppConfig } from '../config/env.js'
import { notFound } from '../lib/errors.js'
import type { Logger } from './logger.js'

/** The slice of the configuration this factory reads. */
export type StorageOptions = Pick<
  AppConfig,
  'AZURE_STORAGE_CONNECTION_STRING' | 'AZURE_STORAGE_CONTAINER'
>

/** Attachment storage on Azure Blob Storage / Azurite. */
export interface Storage {
  upload(blobName: string, data: Buffer, contentType: string): Promise<{ blobName: string; size: number }>
  download(blobName: string): Promise<{ stream: NodeJS.ReadableStream; contentType: string; size: number }>
  remove(blobName: string): Promise<void>
  ping(): Promise<boolean>
}

/**
 * Attachment storage backed by Azure Blob Storage (Azurite in development).
 *
 * Who owns the container depends on the credential, and the two cases cannot
 * share a code path:
 *
 *  - An ACCOUNT KEY is what development uses against Azurite, where nothing
 *    else creates the container. It is created idempotently during startup and,
 *    if the emulator is not ready yet, retried on the first real operation.
 *  - A SAS is what production uses, scoped to one container somebody else
 *    provisioned. Azure refuses container-level operations to such a token
 *    whatever permissions it carries: "Containers can't be created, deleted, or
 *    listed" and "Container metadata and properties can't be read or written"
 *    (https://learn.microsoft.com/rest/api/storageservices/create-user-delegation-sas).
 *    Attempting the creation anyway answers 403 for ever, on every upload,
 *    against a container that works perfectly well.
 */
export async function createStorage(options: StorageOptions, log: Logger): Promise<Storage> {
  const service = BlobServiceClient.fromConnectionString(options.AZURE_STORAGE_CONNECTION_STRING)
  const container = service.getContainerClient(options.AZURE_STORAGE_CONTAINER)

  // The SDK resolves the connection string to a credential, so its type is the
  // answer; matching on the text of the string would be a second parser.
  const ownsContainer = service.credential instanceof StorageSharedKeyCredential
  let containerReady = false

  /** Makes sure the container exists (idempotent and memoized). No-op under a SAS. */
  const ensureContainer = async (): Promise<void> => {
    if (!ownsContainer || containerReady) return
    await container.createIfNotExists()
    containerReady = true
  }

  /**
   * Proves the container is reachable with this credential. Listing one blob
   * rather than `getProperties()`: List Blobs is the only container-level read
   * a container-scoped SAS allows, so the obvious call would report a healthy
   * storage account as down.
   */
  const probe = async (): Promise<void> => {
    await ensureContainer()
    await container.listBlobsFlat().byPage({ maxPageSize: 1 }).next()
  }

  try {
    await probe()
    log.info({ container: options.AZURE_STORAGE_CONTAINER }, 'Attachment container available')
  } catch (error) {
    // Startup is not aborted: /api/health/ready will report it and the container
    // is retried on the first upload or download.
    log.warn(
      { err: error, container: options.AZURE_STORAGE_CONTAINER },
      'Could not reach the attachment container; it will be retried on demand',
    )
  }

  return {
    async upload(blobName, data, contentType) {
      await ensureContainer()
      const blob = container.getBlockBlobClient(blobName)
      await blob.uploadData(data, {
        blobHTTPHeaders: { blobContentType: contentType },
      })
      return { blobName, size: data.byteLength }
    },

    async download(blobName) {
      await ensureContainer()
      const blob = container.getBlockBlobClient(blobName)
      const response = await blob.download()
      if (!response.readableStreamBody) {
        throw notFound(`Attachment "${blobName}" has no downloadable content.`, 'ATTACHMENT_EMPTY')
      }
      return {
        stream: response.readableStreamBody,
        contentType: response.contentType ?? 'application/octet-stream',
        size: response.contentLength ?? 0,
      }
    },

    async remove(blobName) {
      await ensureContainer()
      const blob = container.getBlockBlobClient(blobName)
      await blob.deleteIfExists({ deleteSnapshots: 'include' })
    },

    async ping() {
      try {
        // `ensureContainer` is idempotent: besides checking that Azurite
        // answers, the probe recreates the container if startup could not (or
        // if the volume was wiped while the API was running). That way it does
        // not report "error" for something the service can fix by itself.
        await probe()
        return true
      } catch (error) {
        containerReady = false
        log.warn({ err: error }, 'Blob storage is not responding')
        return false
      }
    },
  }
}
