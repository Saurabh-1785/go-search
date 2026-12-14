export type Mode = 'classic' | 'hybrid'
export const modes: Mode[] = ['classic', 'hybrid']
export const label: Record<Mode, string> = {classic: 'Search', hybrid: 'Search with AI'}
export interface Hit {
  external_id: string
  url: string
  title: string
  snippet: string
  score?: number
  bm25_rank?: number
  bm25_score?: number
  semantic_rank?: number
  cosine_similarity?: number
  rrf_score?: number
}
export interface SearchResponse {
  results: Hit[]
  time_taken_ms: number
  fallback?: boolean
}
export const goApi: string = import.meta.env.VITE_GO_API_URL || '/api/go'
const api = {
  classic: goApi,
  hybrid: import.meta.env.VITE_AI_API_URL || '/api/ai',
}

export async function search(mode: Mode, q: string, signal: AbortSignal): Promise<SearchResponse> {
  const url = api[mode].replace(/\/$/, '') + '/search?' + new URLSearchParams({q})
  const response = await fetch(url, {signal})
  if (!response.ok) {
    const body = await response.json().catch(() => ({}))
    const message = body.error || body.detail
    throw new Error(typeof message === 'string' ? message : `Search service returned HTTP ${response.status}.`)
  }
  const body = await response.json()
  return {...body, results: body.results ?? []} // Go returns null for some empty result sets.
}
