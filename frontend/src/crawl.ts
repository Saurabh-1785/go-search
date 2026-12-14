import { goApi } from './api'

export interface CrawlParams {url: string; depth: number; max_pages: number; workers: number; resume: boolean}
export const limits = {depth: [1, 3], max_pages: [1, 500], workers: [1, 8]} as const

export interface CrawlJob {
  job_id: string
  status: 'pending' | 'running' | 'completed' | 'failed'
  seed_url: string
  params: CrawlParams
  resumed: boolean
  started_at: string
  finished_at?: string
  error?: string
  result?: {
    documents_indexed: number; pages_visited: number; pages_failed: number
    pages_skipped: number; robots_blocked: number; pending_urls: number; duration: string
  }
}

export interface PendingSite {
  seed: string; saved_at: string; pages_done: number; count: number
  urls: {url: string; depth: number}[]; running: boolean
}

export class AdminError extends Error {
  constructor(public status: number, message: string) { super(message) }
}

async function admin<T>(key: string, path: string, init: RequestInit = {}): Promise<T> {
  const headers: Record<string, string> = {Authorization: 'Bearer ' + key}
  if (init.body) headers['Content-Type'] = 'application/json'
  let response: Response
  try {
    response = await fetch(goApi.replace(/\/$/, '') + path, {...init, headers})
  } catch {
    throw new AdminError(0, 'Could not reach the search service.')
  }
  if (response.status === 204) return undefined as T
  const body = await response.json().catch(() => ({}))
  if (response.ok) return body as T
  const message = typeof body.error === 'string' ? body.error : `HTTP ${response.status}`
  if (response.status === 401) throw new AdminError(401, 'The admin key was rejected.')
  if (response.status === 429) throw new AdminError(429, `${message}. Wait a minute and try again.`)
  throw new AdminError(response.status, message.charAt(0).toUpperCase() + message.slice(1) + '.')
}

export const listJobs = (key: string) => admin<{jobs: CrawlJob[]}>(key, '/crawl/jobs').then(r => r.jobs ?? [])
export const listPending = (key: string) => admin<{sites: PendingSite[]}>(key, '/crawl/pending').then(r => r.sites ?? [])
export const startCrawl = (key: string, params: CrawlParams) =>
  admin<{job_id: string}>(key, '/crawl', {method: 'POST', body: JSON.stringify(params)})
export const discardPending = (key: string, seed: string) =>
  admin<void>(key, '/crawl/pending?' + new URLSearchParams({seed}), {method: 'DELETE'})
