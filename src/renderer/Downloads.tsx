import { useEffect, useMemo, useState, type CSSProperties } from 'react'
import type { MediaItem, Quality } from '../contract/types'
import { QUALITIES } from '../contract/constants'
import { episodeHeading, episodeLabel, playableEpisodes } from '../contract/rules'
import { fmt, t } from '../contract/copy'
import type { DownloadSnapshot, DownloadTask } from '../shared/api'
import { extra } from '../copy.extra'
import { dataAttr, EmptyState, EpisodeRangeBar, ErrorState, Icon, IconButton, MediaImage, SelectMenu, Spinner } from './components'
import { MobilePlayerPicker } from './MobilePlayerPicker'
import { pagedEpisodeRanges } from './episode-ranges'
import { errorText, useConfirm, useNotify, useUser } from './state'
import { back, episodePath, go, useBackHandler } from './router'
import { useDeviceLayout } from './device'

const CONCURRENCY = [1, 2, 3]
const RESUMABLE = new Set<DownloadTask['state']>(['paused', 'failed'])

export function formatBytes(bytes: number) {
  const gb = 1024 ** 3
  const mb = 1024 ** 2
  if (bytes >= gb) return `${(bytes / gb).toFixed(bytes >= 10 * gb ? 0 : 1)} GB`
  if (bytes >= mb) return `${Math.round(bytes / mb)} MB`
  if (bytes >= 1024) return `${Math.round(bytes / 1024)} KB`
  return `${Math.max(0, Math.round(bytes))} B`
}

export function formatRate(bytesPerSecond: number) {
  const mb = 1024 ** 2
  if (bytesPerSecond >= mb) return `${(bytesPerSecond / mb).toFixed(1)} MB/s`
  if (bytesPerSecond >= 1024) return `${Math.round(bytesPerSecond / 1024)} KB/s`
  return `${Math.max(0, Math.round(bytesPerSecond))} B/s`
}

export function useDownloads() {
  const api = window.panda.downloads
  const [snapshot, setSnapshot] = useState<DownloadSnapshot>()
  const [error, setError] = useState<unknown>(null)
  const [revision, setRevision] = useState(0)
  useEffect(() => {
    if (!api) return
    let active = true
    const unsubscribe = api.subscribe(next => { if (active) setSnapshot(next) })
    api.get().then(next => { if (active) setSnapshot(next) }, problem => { if (active) setError(problem) })
    return () => { active = false; unsubscribe() }
  }, [api, revision])
  return { snapshot, error, reload: () => { setError(null); setRevision(value => value + 1) } }
}

function useAction() {
  const notify = useNotify()
  return (operation: () => Promise<void>, done?: string) => void operation().then(() => { if (done) notify(done) }, error => notify(errorText(error)))
}

function percent(task: DownloadTask) {
  return Math.min(100, Math.floor(task.progress * 100))
}

function episodeName(work: MediaItem | undefined, task: DownloadTask) {
  if (!work?.episodes) return extra.downloadMovie
  return episodeHeading(work, task.episode) ?? episodeLabel(work, task.episode)
}

function taskStatus(task: DownloadTask, blocked: DownloadSnapshot['blocked']) {
  switch (task.state) {
    case 'queued': return blocked === 'wifi' ? extra.downloadWaitingWifi : blocked === 'offline' ? extra.downloadWaitingNetwork : extra.downloadQueued
    case 'resolving': return extra.downloadResolving
    case 'downloading': {
      const parts = [`${percent(task)}%`]
      if (task.totalBytes && task.totalBytes > 0) parts.push(`${formatBytes(task.bytes)} / ${formatBytes(task.totalBytes)}`)
      else if (task.bytes > 0) parts.push(formatBytes(task.bytes))
      if (task.speed && task.speed > 0) parts.push(formatRate(task.speed))
      return parts.join(' · ')
    }
    case 'paused': return task.progress > 0 ? `${extra.downloadPaused} · ${percent(task)}%` : extra.downloadPaused
    case 'failed': return task.error ?? extra.downloadFailed
    case 'done': return formatBytes(task.bytes)
  }
}

function Thumb({ work }: { work?: MediaItem }) {
  return <div className="poster download-row__poster">
    <MediaImage src={work?.poster} fallback={<span className="card__fallback">{work?.title}</span>} />
  </div>
}

function TaskRow({ task, work, blocked, episodeOnly = false }: { task: DownloadTask; work?: MediaItem; blocked: DownloadSnapshot['blocked']; episodeOnly?: boolean }) {
  const api = window.panda.downloads!
  const confirm = useConfirm()
  const act = useAction()
  const name = episodeName(work, task)
  const title = episodeOnly ? name : work?.title ?? ''
  const done = task.state === 'done'
  const playable = done || Boolean(task.playable)
  const playHref = `#${episodePath(task.workId, task.episode, task.episodeKey)}${episodePath(task.workId, task.episode, task.episodeKey).includes('?') ? '&' : '?'}cache=1`
  const action = task.state === 'failed'
    ? { icon: 'refresh' as const, label: extra.downloadRetry, run: () => api.resume([task.id]) }
    : task.state === 'paused'
      ? { icon: 'download' as const, label: extra.downloadResume, run: () => api.resume([task.id]) }
      : !done ? { icon: 'pause' as const, label: extra.downloadPause, run: () => api.pause([task.id]) } : undefined
  const remove = async () => {
    const label = work?.episodes ? `${work.title} ${name}` : work?.title ?? name
    if (!await confirm({ title: fmt(extra.downloadRemoveConfirm, { title: label }), confirm: extra.downloadDelete, danger: true })) return
    act(() => api.remove([task.id]), extra.downloadRemoved)
  }
  const body = <>
    {!episodeOnly && <Thumb work={work} />}
    <span className="download-row__text">
      <span className="download-row__title" title={title}>{title}</span>
      {!episodeOnly && <span className="download-row__sub">{name}</span>}
      {!done && <span className="download-row__bar" role="progressbar" aria-label={name} aria-valuemin={0} aria-valuemax={100} aria-valuenow={percent(task)}>
        <i style={{ '--p': `${percent(task)}%` } as CSSProperties} data-paused={dataAttr(task.state !== 'downloading')} />
      </span>}
      <span className="download-row__status" data-error={dataAttr(task.state === 'failed')}>{taskStatus(task, blocked)}</span>
    </span>
  </>
  return <li className="download-row" data-state={task.state}>
    {playable
      ? <a className="download-row__main" href={playHref} aria-label={`${extra.downloadPlay} ${work?.title ?? ''} ${name}`}>{body}</a>
      : <div className="download-row__main">{body}</div>}
    <div className="download-row__actions">
      {playable && <a className="icon-btn download-row__play" href={playHref} aria-label={extra.downloadPlay} tabIndex={-1}><Icon name="play" /></a>}
      {action && <IconButton name={action.icon} label={action.label} onClick={() => act(action.run)} />}
      <IconButton name="trash" label={extra.downloadDelete} onClick={() => void remove()} />
    </div>
  </li>
}

function StorageCard({ snapshot }: { snapshot: DownloadSnapshot }) {
  const api = window.panda.downloads!
  const act = useAction()
  const { used, free } = snapshot.storage
  const share = used + free > 0 ? Math.max(used > 0 ? 2 : 0, Math.round((used / (used + free)) * 100)) : 0
  const Choice = typeof PointerEvent !== 'undefined' ? MobilePlayerPicker : SelectMenu
  const wifiOnly = snapshot.settings.wifiOnly
  return <section className="setgroup downloads-storage">
    <h2 className="setgroup__label"><Icon name="folder" size="sm" />{extra.downloadStorage}</h2>
    <div className="downloads-storage__meter">
      <div className="downloads-storage__text">
        <span>{fmt(extra.downloadStorageUsed, { used: formatBytes(used) })}</span>
        {free > 0 && <span>{fmt(extra.downloadStorageFree, { free: formatBytes(free) })}</span>}
      </div>
      <div className="update-progress downloads-storage__bar" role="progressbar" aria-label={extra.downloadStorage} aria-valuemin={0} aria-valuemax={100} aria-valuenow={share}>
        <span className="update-progress__fill" style={{ width: `${share}%` }} />
      </div>
    </div>
    <div className="setrow">
      <span className="setrow__label">{extra.downloadWifiOnly}</span>
      <button type="button" role="switch" className="switch" aria-label={extra.downloadWifiOnly} aria-checked={wifiOnly}
        data-checked={dataAttr(wifiOnly)} onClick={() => act(() => api.configure({ wifiOnly: !wifiOnly }))}><span className="switch__thumb" /></button>
    </div>
    <div className="setrow">
      <span className="setrow__label">{extra.downloadConcurrency}</span>
      <Choice anchored className="select" label={extra.downloadConcurrency} items={CONCURRENCY.map(value => ({ value, label: String(value) }))}
        value={snapshot.settings.concurrency} onChange={concurrency => act(() => api.configure({ concurrency }))}>
        <span>{snapshot.settings.concurrency}</span><Icon name="chevron-down" size="sm" />
      </Choice>
    </div>
  </section>
}

/** The downloads tab of 「我的」: storage, running copies, then finished titles. */
export function DownloadsPanel() {
  const { snapshot, error, reload } = useDownloads()
  const api = window.panda.downloads
  const confirm = useConfirm()
  const act = useAction()
  if (!api) return null
  if (error) return <ErrorState error={error} retry={reload} />
  if (!snapshot) return <Spinner />
  const byWork = new Map(snapshot.works.map(work => [work.id, work]))
  const active = snapshot.tasks.filter(task => task.state !== 'done').sort((a, b) => a.addedAt - b.addedAt)
  const running = active.some(task => !RESUMABLE.has(task.state))
  const finished = snapshot.works.map(work => {
    const tasks = snapshot.tasks.filter(task => task.workId === work.id && task.state === 'done')
    return { work, count: tasks.length, bytes: tasks.reduce((total, task) => total + task.bytes, 0) }
  }).filter(entry => entry.count > 0)
  const clearAll = async () => {
    if (!await confirm({ title: extra.downloadClearAllConfirm, confirm: t.action.clear, danger: true })) return
    act(() => api.remove(snapshot.tasks.map(task => task.id)), extra.downloadRemoved)
  }
  return <div className="downloads fade-in">
    <div className="settings__body downloads__settings"><StorageCard snapshot={snapshot} /></div>
    {active.length > 0 && <section className="section downloads__group">
      <header className="section__head">
        <div className="section__title-row"><h2 className="section__title">{extra.downloadActive}</h2><span className="watch-eps__count">{active.length}</span></div>
        <button type="button" className="text-btn" onClick={() => act(() => running
          ? api.pause(active.map(task => task.id))
          : api.resume(active.map(task => task.id)))}>{running ? extra.downloadPauseAll : extra.downloadResumeAll}</button>
      </header>
      <ul className="downloads__list">{active.map(task => <TaskRow key={task.id} task={task} work={byWork.get(task.workId)} blocked={snapshot.blocked} />)}</ul>
    </section>}
    {finished.length > 0 && <section className="section downloads__group">
      <header className="section__head"><h2 className="section__title">{extra.downloadFinished}</h2></header>
      <ul className="downloads__list">{finished.map(({ work, count, bytes }) => <li className="download-row" key={work.id}>
        <a className="download-row__main" href={`#/me/downloads/${work.id}`}>
          <Thumb work={work} />
          <span className="download-row__text">
            <span className="download-row__title" title={work.title}>{work.title}</span>
            <span className="download-row__status">{work.episodes
              ? `${fmt(extra.downloadEpisodes, { n: count, unit: work.unit ?? extra.episodeUnit })} · ${formatBytes(bytes)}`
              : formatBytes(bytes)}</span>
          </span>
        </a>
        <Icon name="chevron-right" className="download-row__chevron" />
      </li>)}</ul>
    </section>}
    {snapshot.tasks.length === 0
      ? <EmptyState icon="download" text={extra.downloadEmpty}><p className="downloads__hint">{extra.downloadEmptyHint}</p></EmptyState>
      : <div className="downloads__footer"><button type="button" className="btn btn--sm btn--danger" onClick={() => void clearAll()}>{extra.downloadClearAll}</button></div>}
  </div>
}

/** One title's copies, episode by episode. */
export function DownloadWorkPage({ id }: { id: string }) {
  const { snapshot, error, reload } = useDownloads()
  const api = window.panda.downloads
  const confirm = useConfirm()
  const act = useAction()
  const phone = useDeviceLayout(window.panda.app.platform) === 'phone'
  const work = snapshot?.works.find(entry => entry.id === id)
  const tasks = useMemo(() => (snapshot?.tasks ?? []).filter(task => task.workId === id).sort((a, b) => a.episode - b.episode), [snapshot, id])
  if (!api) return null
  const head = <header className="page__head downloads-work__head">
    {phone && <IconButton name="arrow-left" label={t.action.back} onClick={() => back('/me/downloads')} />}
    <h1 className="page__title">{work?.title ?? extra.downloads}</h1>
  </header>
  if (error) return <main className="page">{head}<ErrorState error={error} retry={reload} /></main>
  if (!snapshot) return <main className="page">{head}<Spinner /></main>
  if (!work || !tasks.length) return <main className="page">{head}<EmptyState icon="download" text={extra.downloadEmpty}><a className="btn" href="#/me/downloads">{extra.downloadView}</a></EmptyState></main>
  const bytes = tasks.reduce((total, task) => total + task.bytes, 0)
  const removeAll = async () => {
    if (!await confirm({ title: fmt(extra.downloadRemoveWorkConfirm, { title: work.title }), confirm: extra.downloadDelete, danger: true })) return
    act(async () => { await api.remove(tasks.map(task => task.id)); back('/me/downloads') }, extra.downloadRemoved)
  }
  return <main className="page downloads-work">
    {head}
    <div className="downloads-work__summary">
      <Thumb work={work} />
      <div className="downloads-work__info">
        <span className="download-row__status">{work.episodes
          ? `${fmt(extra.downloadEpisodes, { n: tasks.length, unit: work.unit ?? extra.episodeUnit })} · ${formatBytes(bytes)}`
          : formatBytes(bytes)}</span>
        <div className="downloads-work__actions">
          {Boolean(work.episodes) && <button type="button" className="btn btn--sm" onClick={() => go(`/detail/${work.id}`)}><Icon name="plus" size="sm" />{extra.downloadMore}</button>}
          <button type="button" className="btn btn--sm btn--danger" onClick={() => void removeAll()}><Icon name="trash" size="sm" />{extra.downloadRemoveWork}</button>
        </div>
      </div>
    </div>
    <ul className="downloads__list">{tasks.map(task => <TaskRow key={task.id} task={task} work={work} blocked={snapshot.blocked} episodeOnly />)}</ul>
  </main>
}

/** Picks episodes to keep for offline viewing, over the watch page's details. */
export function DownloadSheet({ item, onClose }: { item: MediaItem; onClose(): void }) {
  const api = window.panda.downloads!
  const { snapshot } = useDownloads()
  const { state } = useUser()
  const notify = useNotify()
  const [quality, setQuality] = useState<Quality>(state.settings.quality)
  const [selected, setSelected] = useState<ReadonlySet<number>>(() => new Set())
  const [from, setFrom] = useState<number>()
  const [busy, setBusy] = useState(false)
  useBackHandler(true, onClose)
  const titled = Boolean(item.episodeTitles?.length)
  const ranges = useMemo(() => pagedEpisodeRanges(item.episodes ?? 0, titled ? 10 : 30, item.episodeNumbers), [item.episodes, item.episodeNumbers, titled])
  const range = ranges.find(entry => entry.from === from) ?? ranges[0]
  const numbers = range ? playableEpisodes(item, range.from, range.to) : []
  const existing = new Map((snapshot?.tasks ?? []).filter(task => task.workId === item.id).map(task => [task.episode, task]))
  const open = (number: number) => {
    const task = existing.get(number)
    return !task || RESUMABLE.has(task.state)
  }
  const pageChoices = numbers.filter(open)
  const pageSelected = pageChoices.length > 0 && pageChoices.every(number => selected.has(number))
  const unit = item.unit ?? extra.episodeUnit
  const toggle = (number: number) => setSelected(previous => {
    const next = new Set(previous)
    if (next.has(number)) next.delete(number)
    else next.add(number)
    return next
  })
  const togglePage = () => setSelected(previous => {
    const next = new Set(previous)
    for (const number of pageChoices) {
      if (pageSelected) next.delete(number)
      else next.add(number)
    }
    return next
  })
  const submit = async () => {
    const episodes = [...selected].sort((a, b) => a - b).map(episode => ({ episode, key: item.episodeKeys?.[episode - 1] }))
    if (!episodes.length) return
    setBusy(true)
    try {
      await api.add(item, episodes, quality)
      notify(fmt(extra.downloadAddedCount, { n: episodes.length }), { label: extra.downloadView, onClick: () => go('/me/downloads') })
      onClose()
    } catch (error) {
      notify(errorText(error))
      setBusy(false)
    }
  }
  const Choice = typeof PointerEvent !== 'undefined' ? MobilePlayerPicker : SelectMenu
  return <section className="episode-sheet download-sheet" aria-label={extra.downloadTitle} onKeyDown={event => {
    if (event.key === 'Escape') { event.preventDefault(); onClose() }
  }}>
    <header className="episode-picker__head">
      <h2 className="section__title">{extra.downloadTitle}</h2>
      <Choice anchored className="select download-sheet__quality" label={extra.downloadQuality} items={QUALITIES.map(value => ({ value, label: value }))} value={quality} onChange={value => setQuality(value as Quality)}>
        <span>{quality}</span><Icon name="chevron-down" size="sm" />
      </Choice>
      <button type="button" className="icon-btn" aria-label={t.action.close} onClick={onClose} autoFocus><Icon name="close" /></button>
    </header>
    {range && <EpisodeRangeBar ranges={ranges} activeFrom={range.from} onSelect={setFrom} />}
    <div className="episode-picker__body">
      <div className={`${titled ? 'eplist' : 'eps'} fade-in`} key={range?.from}>
        {numbers.map(number => {
          const task = existing.get(number)
          const available = open(number)
          const checked = selected.has(number)
          const label = episodeLabel(item, number)
          const status = task ? task.state === 'done' ? extra.downloadDone : RESUMABLE.has(task.state) ? taskStatus(task, snapshot?.blocked) : extra.downloadActive : ''
          return <button type="button" key={number} className={titled ? 'eplist__item' : 'ep'} aria-pressed={checked} disabled={!available}
            aria-label={status ? `${label} ${status}` : label} data-selected={dataAttr(checked)} data-download={task?.state}
            onClick={() => toggle(number)}>
            {titled ? <><span className="eplist__num">{label}</span><span className="eplist__title">{item.episodeTitles?.[number - 1]}</span></> : number}
            {task && <span className="ep__badge" aria-hidden="true"><Icon name={task.state === 'done' ? 'check' : 'download'} size="sm" /></span>}
          </button>
        })}
      </div>
    </div>
    <footer className="download-sheet__foot">
      <button type="button" className="text-btn" disabled={!pageChoices.length} onClick={togglePage}>{pageSelected ? extra.downloadClearSelection : extra.downloadSelectPage}</button>
      <a className="text-btn" href="#/me/downloads">{extra.downloadView}</a>
      <button type="button" className="btn btn--primary" disabled={!selected.size || busy} onClick={() => void submit()}>
        <Icon name="download" size="sm" />{fmt(extra.downloadSelected, { n: selected.size, unit })}
      </button>
    </footer>
  </section>
}
