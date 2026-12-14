import { useCallback, useEffect, useState } from 'react'
import { ChevronRight, KeyRound, LogOut, Play, RotateCw, Trash2 } from 'lucide-react'
import {
  AdminError, discardPending, limits, listJobs, listPending, startCrawl,
  type CrawlJob, type CrawlParams, type PendingSite,
} from './crawl'

const KEY = 'gosearch-admin-key'
const POLL_MS = 4000 // admin routes allow 0.5 requests/s per client
const defaults: CrawlParams = {url: '', depth: 2, max_pages: 50, workers: 3, resume: false}

const savedKey = () => sessionStorage.getItem(KEY) || localStorage.getItem(KEY) || ''
const message = (e: unknown) => e instanceof Error ? e.message : String(e)
const when = (iso: string) => new Date(iso).toLocaleString(undefined, {dateStyle: 'medium', timeStyle: 'short'})

function Unlock({onUnlock}: {onUnlock: (key: string, remember: boolean) => Promise<void>}) {
  const [key, setKey] = useState('')
  const [remember, setRemember] = useState(false)
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  return <form className="panel unlock" onSubmit={async e => {
    e.preventDefault(); setBusy(true); setError('')
    try { await onUnlock(key.trim(), remember) } catch (err) { setError(message(err)) } finally { setBusy(false) }
  }}>
    <h2><KeyRound size={18}/> Admin key</h2>
    <p className="hint">Crawling changes the index, so it needs the server's <code>ADMIN_API_KEY</code>.</p>
    <input className="field" type="password" aria-label="Admin API key" placeholder="Admin API key" autoComplete="current-password"
      value={key} onChange={e => setKey(e.target.value)}/>
    <label className="check"><input type="checkbox" checked={remember} onChange={e => setRemember(e.target.checked)}/>
      Remember on this device</label>
    {error && <p role="alert" className="notice">{error}</p>}
    <button className="submit" disabled={busy || key.trim().length < 16} type="submit">{busy ? 'Checking…' : 'Unlock'}</button>
  </form>
}

function NumberField({name, label, value, onChange}: {
  name: keyof typeof limits; label: string; value: number; onChange: (v: number) => void
}) {
  const [min, max] = limits[name]
  return <label className="num">{label}
    <input className="field" type="number" min={min} max={max} required value={value}
      onChange={e => onChange(e.target.valueAsNumber)}/>
    <span className="hint">{min}–{max}</span>
  </label>
}

function JobRow({job}: {job: CrawlJob}) {
  const r = job.result
  return <li className="job">
    <div className="job-head">
      <span className={'badge ' + job.status}>{job.status}</span>
      <span className="job-url">{job.seed_url}</span>
      {job.resumed && <span className="tag">resumed</span>}
    </div>
    <div className="job-meta">
      depth {job.params.depth} · {job.params.max_pages} pages · {job.params.workers} workers · started {when(job.started_at)}
    </div>
    {r && <div className="job-meta">
      {r.pages_visited} visited · {r.documents_indexed} indexed · {r.pages_failed} failed
      {r.robots_blocked > 0 && ` · ${r.robots_blocked} blocked by robots.txt`} · {r.duration}
      {' · '}<strong>{r.pending_urls} unvisited saved</strong>
    </div>}
    {job.error && <p className="notice">{job.error}</p>}
  </li>
}

function PendingRow({site, onResume, onDiscard}: {
  site: PendingSite; onResume: () => void; onDiscard: () => void
}) {
  return <li className="job">
    <div className="job-head">
      <span className="job-url">{site.seed}</span>
      <span className="tag">{site.count} unvisited</span>
    </div>
    <div className="job-meta">{site.pages_done} pages crawled so far · saved {when(site.saved_at)}</div>
    <div className="row-actions">
      <button className="small primary" disabled={site.running} onClick={onResume}>
        <Play size={14}/>{site.running ? 'Crawling…' : 'Resume'}</button>
      <button className="small" disabled={site.running} onClick={onDiscard}><Trash2 size={14}/>Discard</button>
    </div>
    <details><summary><ChevronRight size={14}/>Show URLs{site.urls.length < site.count && ` (first ${site.urls.length})`}</summary>
      <ul className="url-list">{site.urls.map(u => <li key={u.url}>
        <span className="hint">d{u.depth}</span> {/^https?:\/\//i.test(u.url) ? <a href={u.url}>{u.url}</a> : u.url}
      </li>)}</ul>
    </details>
  </li>
}

export function CrawlPage() {
  const [key, setKey] = useState(savedKey)
  const [jobs, setJobs] = useState<CrawlJob[]>([])
  const [pending, setPending] = useState<PendingSite[]>([])
  const [params, setParams] = useState(defaults)
  const [error, setError] = useState('')
  const [info, setInfo] = useState('')
  const [busy, setBusy] = useState(false)
  const running = jobs.some(j => j.status === 'running' || j.status === 'pending')

  const lock = useCallback(() => {
    sessionStorage.removeItem(KEY); localStorage.removeItem(KEY); setKey(''); setJobs([]); setPending([])
  }, [])
  const fail = useCallback((e: unknown) => {
    if (e instanceof AdminError && e.status === 401) lock()
    setError(message(e))
  }, [lock])
  const refresh = useCallback(async (k = key) => {
    const [j, p] = await Promise.all([listJobs(k), listPending(k)])
    setJobs(j); setPending(p)
  }, [key])

  // Load once per key; refresh/fail are stable for a given key.
  useEffect(() => { if (key) refresh().catch(fail) }, [key, refresh, fail])

  // Poll while a crawl runs; reload the unvisited lists when it finishes.
  useEffect(() => {
    if (!key || !running) return
    const timer = setInterval(() => {
      listJobs(key).then(next => {
        setJobs(next)
        if (!next.some(j => j.status === 'running' || j.status === 'pending')) listPending(key).then(setPending).catch(fail)
      }).catch(fail)
    }, POLL_MS)
    return () => clearInterval(timer)
  }, [key, running, fail])

  async function unlock(k: string, remember: boolean) {
    await refresh(k)
    ;(remember ? localStorage : sessionStorage).setItem(KEY, k)
    setKey(k); setError('')
  }

  async function submit(p: CrawlParams) {
    setBusy(true); setError(''); setInfo('')
    try {
      const {job_id} = await startCrawl(key, p)
      setInfo(`Crawl ${job_id} started${p.resume ? ' from the saved unvisited URLs' : ''}.`)
      setJobs(await listJobs(key))
    } catch (e) { fail(e) } finally { setBusy(false) }
  }

  if (!key) return <div className="crawl-page"><h1>Crawler</h1><Unlock onUnlock={unlock}/></div>

  const set = <K extends keyof CrawlParams>(k: K, v: CrawlParams[K]) => setParams(p => ({...p, [k]: v}))
  const known = pending.some(s => s.seed.replace(/\/$/, '') === params.url.trim().replace(/\/$/, ''))

  return <div className="crawl-page">
    <div className="page-head">
      <h1>Crawler</h1>
      <div className="row-actions">
        <button className="small" onClick={() => refresh().catch(fail)}><RotateCw size={14}/>Refresh</button>
        <button className="small" onClick={lock}><LogOut size={14}/>Lock</button>
      </div>
    </div>

    <form className="panel crawl-form" onSubmit={e => { e.preventDefault(); submit({...params, url: params.url.trim()}) }}>
      <h2>New crawl</h2>
      <label className="wide">Start URL
        <input className="field" type="url" required placeholder="https://go.dev"
          value={params.url} onChange={e => set('url', e.target.value)}/>
      </label>
      <div className="nums">
        <NumberField name="depth" label="Depth" value={params.depth} onChange={v => set('depth', v)}/>
        <NumberField name="max_pages" label="Max pages" value={params.max_pages} onChange={v => set('max_pages', v)}/>
        <NumberField name="workers" label="Workers" value={params.workers} onChange={v => set('workers', v)}/>
      </div>
      <label className="check"><input type="checkbox" checked={params.resume} onChange={e => set('resume', e.target.checked)}/>
        Resume from this site's saved unvisited URLs{params.resume && !known && params.url && ' (none saved yet: starts fresh)'}</label>
      <p className="hint">Links the crawl finds but does not visit (page limit reached, server stopped) are saved per site.
        Resume continues from them; max pages then counts new pages.</p>
      {error && <p role="alert" className="notice">{error}</p>}
      {info && <p role="status" className="notice ok">{info}</p>}
      <button className="submit" disabled={busy} type="submit"><Play size={15}/>{busy ? 'Starting…' : 'Start crawl'}</button>
    </form>

    <section className="panel">
      <h2>Unvisited URLs <span className="hint">({pending.length} {pending.length === 1 ? 'site' : 'sites'})</span></h2>
      {pending.length ? <ul>{pending.map(site => <PendingRow key={site.seed} site={site}
        onResume={() => submit({...params, url: site.seed, resume: true})}
        onDiscard={() => {
          if (!confirm(`Discard ${site.count} unvisited URLs saved for ${site.seed}?`)) return
          discardPending(key, site.seed).then(() => listPending(key)).then(setPending).catch(fail)
        }}/>)}</ul>
        : <p className="hint">None saved. A crawl that stops at its page limit saves the links it did not reach here.</p>}
    </section>

    <section className="panel">
      <h2>Jobs {running && <span className="hint">(updating)</span>}</h2>
      {jobs.length ? <ul>{jobs.map(job => <JobRow key={job.job_id} job={job}/>)}</ul>
        : <p className="hint">No crawls since the server started.</p>}
    </section>
  </div>
}
