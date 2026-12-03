import { useEffect, useRef, useState } from 'react'
import { createRoot } from 'react-dom/client'
import { CornerDownLeft, GitCompareArrows, Github, Layers3, ScanSearch, Search } from 'lucide-react'
import { label, modes, search, type Mode } from './api'
import { Results, type LoadState } from './Results'
import './style.css'

function readRoute() {
  const params = new URLSearchParams(location.search)
  const mode: Mode = params.get('mode') === 'hybrid' ? 'hybrid' : 'classic'
  return {q: params.get('q')?.trim() || '', mode, compare: params.get('compare') === '1'}
}
type Route = ReturnType<typeof readRoute>

function Brand() {
  return <><span className="brand-icon"><Layers3 aria-hidden="true"/></span><span>GoSearch</span></>
}

function App() {
  const [route, setRoute] = useState(readRoute)
  const [draft, setDraft] = useState(route.q)
  const [loads, setLoads] = useState<Partial<Record<Mode, LoadState>>>({})
  const [panel, setPanel] = useState<Mode>(route.mode)
  const input = useRef<HTMLInputElement>(null)
  const home = !route.q

  function navigate(next: Route) {
    const params = new URLSearchParams()
    if (next.q) params.set('q', next.q)
    if (next.mode === 'hybrid') params.set('mode', next.mode)
    if (next.compare) params.set('compare', '1')
    const url = location.pathname + (params.size ? '?' + params : '')
    if (url !== location.pathname + location.search) history.pushState(null, '', url)
    setLoads({})
    setRoute(next)
    setPanel(next.mode)
  }
  useEffect(() => {
    function restore() {
      const next = readRoute()
      setDraft(next.q); setRoute(next); setPanel(next.mode); setLoads({})
    }
    window.addEventListener('popstate', restore)
    return () => window.removeEventListener('popstate', restore)
  }, [])
  useEffect(() => {
    document.title = route.q ? route.q + ' · GoSearch' : 'GoSearch'
    if (!route.q) return
    const controller = new AbortController()
    for (const mode of route.compare ? modes : [route.mode]) {
      search(mode, route.q, controller.signal)
        .then(data => {if (!controller.signal.aborted) setLoads(prev => ({...prev, [mode]: {data}}))})
        .catch(error => {
          if (!controller.signal.aborted) setLoads(prev => ({...prev, [mode]: {
            error: error instanceof TypeError ? 'Could not reach the search service.' : error.message,
          }}))
        })
    }
    return () => controller.abort()
  }, [route])

  function setMode(mode: Mode) {
    if (mode === route.mode) return
    navigate({...route, mode, q: home ? '' : draft.trim() || route.q})
  }

  return <div className="app">
    <header className="flex items-center justify-between">
      <a className="brand" href="./" onClick={e => {
        if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return
        e.preventDefault(); setDraft(''); navigate({q:'',mode:'classic',compare:false}); input.current?.focus()
      }}><Brand/></a>
      <a className="repo flex items-center gap-2" href="https://github.com/Saurabh-1785/go-search"><Github size={17}/>GitHub</a>
    </header>
    <main className={home ? 'home' : 'search-page'}>
      <div className="search-block">
        {home && <h1 className="hero-brand"><Brand/></h1>}
        <form role="search" onSubmit={e => {
          e.preventDefault()
          if (draft.trim()) navigate({...route, q:draft.trim()})
        }}>
          <Search aria-hidden="true" size={21}/>
          <input ref={input} aria-label="Search the index" placeholder="Search the index…" value={draft}
            onChange={e => setDraft(e.target.value)} autoComplete="off" type="search"/>
          <button className="submit" disabled={!draft.trim()} type="submit">Search <CornerDownLeft size={15}/></button>
        </form>
        <div className="options">
          <div className="selector" role="group" aria-label="Search mode">{modes.map(mode =>
            <button key={mode} aria-pressed={route.mode === mode} onClick={() => setMode(mode)}>
              {mode === 'classic' ? <Search size={15}/> : <ScanSearch size={16}/>} {label[mode]}
            </button>)}</div>
          {home ? <p className="mode-info">{route.mode === 'classic' ?
            'Find pages by keyword with BM25 ranking.' : 'Combine keyword matches with semantic similarity.'}</p> :
            <button className="compare" aria-pressed={route.compare} onClick={() => navigate({...route, compare:!route.compare})}>
              <GitCompareArrows size={16}/>{route.compare ? 'Close comparison' : 'Compare Results'}</button>}
        </div>
      </div>
      {!home && <section className="result-area" aria-label="Search results">
        {route.compare && <div className="panel-switch" role="group" aria-label="Comparison panel">{modes.map(mode =>
          <button key={mode} aria-pressed={panel === mode} onClick={() => setPanel(mode)}>{label[mode]}</button>)}</div>}
        <div className={route.compare ? 'columns' : 'single'}>
          {(route.compare ? modes : [route.mode]).map(mode => <section key={mode} className={panel === mode ? 'active-panel' : ''}>
            {route.compare && <h2>{mode === 'classic' ? 'Classic ranking' : 'Hybrid ranking'}</h2>}
            <Results state={loads[mode]} mode={mode} compare={route.compare}
              other={loads[mode === 'classic' ? 'hybrid' : 'classic']?.data}
              onClassic={() => navigate({...route, mode:'classic', compare:false})}/>
          </section>)}
        </div>
      </section>}
    </main>
  </div>
}
createRoot(document.getElementById('root')!).render(<App/>)
