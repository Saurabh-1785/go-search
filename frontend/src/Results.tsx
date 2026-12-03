import { ChevronRight } from 'lucide-react'
import type { Hit, Mode, SearchResponse } from './api'

export interface LoadState { data?: SearchResponse; error?: string }

function Snippet({text}: {text: string}) {
  // Go escapes all source text before inserting its own highlight tags.
  const entities: Record<string, string> = {'&amp;':'&', '&lt;':'<', '&gt;':'>', '&#34;':'"', '&#39;':"'"}
  const decode = (s: string) => s.replace(/&(?:amp|lt|gt|#34|#39);/g, value => entities[value])
  return <p className="snippet">{text.split(/(<mark>[\s\S]*?<\/mark>)/g).map((part, i) =>
    part.startsWith('<mark>') ? <mark key={i}>{decode(part.slice(6, -7))}</mark> : decode(part))}</p>
}

function Result({hit, index, comparison}: {hit: Hit; index: number; comparison?: string}) {
  const details = [
    ['BM25 rank', hit.bm25_rank ?? (hit.score !== undefined ? index : undefined)],
    ['BM25 score', hit.bm25_score ?? hit.score], ['Semantic rank', hit.semantic_rank],
    ['Cosine similarity', hit.cosine_similarity], ['RRF score', hit.rrf_score],
  ] as const
  const source = hit.semantic_rank ? (hit.bm25_rank ? 'Keyword and semantic' : 'Semantic') : 'Keyword'
  const safeLink = /^https?:\/\//i.test(hit.url)
  return <li className="result">
    <div className="source">{comparison && <span className="rank-change">{comparison}</span>}{hit.url}</div>
    <h3>{safeLink ? <a href={hit.url}>{hit.title || hit.url}</a> : hit.title}</h3>
    {hit.snippet && <Snippet text={hit.snippet}/>}
    <details><summary><ChevronRight size={14}/>Ranking Details</summary>
      <dl><dt>Retrieved by</dt><dd>{source}</dd>{details.flatMap(([name, value]) => value === undefined ? [] :
        [<dt key={name}>{name}</dt>, <dd key={name+'-value'}>{Number.isInteger(value) ? value : value.toPrecision(5)}</dd>])}</dl>
    </details>
  </li>
}

export function Results({state, mode, other, compare, onClassic}: {
  state?: LoadState; mode: Mode; other?: SearchResponse; compare: boolean; onClassic: () => void
}) {
  const data = state?.data
  if (state?.error) return <div role="alert" className="notice">{state.error} {mode === 'hybrid' &&
    <button className="text-link" onClick={onClassic}>Use classic search</button>}</div>
  if (!data) return <p role="status" className="status">Searching…</p>
  const otherRanks = new Map<string, number>()
  other?.results.forEach((r, i) => {if (!otherRanks.has(r.external_id)) otherRanks.set(r.external_id, i+1)})
  return <>
    <p className="status" role="status">{data.results.length} {data.results.length === 1 ? 'result' : 'results'} returned
      <span aria-hidden="true"> · </span>{data.time_taken_ms.toLocaleString(undefined, {maximumFractionDigits:2})} ms</p>
    {data.fallback && <p className="notice" role="status">Semantic retrieval is unavailable. Showing BM25 results.</p>}
    {!data.results.length && <p>No matches for this query. Try another search term.</p>}
    <ol>{data.results.map((hit, i) => {
      const rank = i+1
      const otherRank = otherRanks.get(hit.external_id)
      let comparison: string | undefined
      if (compare && other) {
        const otherName = mode === 'classic' ? 'hybrid' : 'classic'
        comparison = otherRank ? (otherRank === rank ? `#${rank} in both` : `#${rank} here · #${otherRank} in ${otherName}`) : `#${rank} · only here`
      }
      return <Result key={hit.external_id + ':' + i} hit={hit} index={rank} comparison={comparison}/>
    })}</ol>
  </>
}
