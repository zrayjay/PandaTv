import type { MediaItem, Playback } from '../contract/types'
import { extra } from '../copy.extra'
import { md5Hex } from '../shared/hash'
import type {
  Availability, DownloadNetwork, DownloadSettings, DownloadSnapshot, DownloadsApi, DownloadState, DownloadTask,
} from '../shared/api'

/** Media fields kept from the resolved playback, so the offline copy plays like the online one. */
type SavedMedia = Pick<Playback, 'format' | 'quality' | 'duration' | 'durationSource' | 'intro' | 'outro'>
type SavedTask = DownloadTask & { media?: SavedMedia }
type SavedTasks = { version: 1; tasks: SavedTask[]; settings: DownloadSettings }
type SavedWorks = { version: 1; works: MediaItem[] }

export type NativeTask = { state: 'running' | 'done' | 'failed' | 'partial'; done: number; total: number; bytes: number; playable?: boolean; error?: string }
export type NativeStatus = { tasks: Record<string, NativeTask>; used: number; free: number; network: DownloadNetwork }

export interface OfflineHost {
  status(): Promise<NativeStatus>
  start(id: string, url: string, format: Playback['format']): Promise<void>
  stop(id: string): Promise<void>
  remove(ids: string[]): Promise<void>
  keepAlive(active: number): Promise<void>
  /** Address of a finished copy's entry file. */
  address(id: string, format: Playback['format']): string
  /** A self-contained copy of a poster, or null when it cannot be read. */
  poster(url: string): Promise<string | null>
}

export interface DownloadStore {
  read(key: string): Promise<string | null>
  write(key: string, value: string): Promise<void>
}

export interface DownloadDeps {
  host: OfflineHost
  store: DownloadStore
  resolve(task: DownloadTask): Promise<Playback>
  online(): boolean
  now?(): number
  setTimer?(callback: () => void, ms: number): () => void
}

export interface MobileDownloads extends DownloadsApi {
  /** The finished copy of an episode, ready to hand to the player. */
  offlinePlayback(workId: string, episode: number, episodeKey?: string, partial?: boolean): Promise<Playback | undefined>
  /** The title as it was saved with its downloads. */
  work(workId: string): Promise<MediaItem | undefined>
  /** The finished episodes of a title, shaped like an online catalogue. */
  offlineAvailability(workId: string): Promise<Availability | undefined>
}

export const OFFLINE_CANDIDATE = 'offline:'
const TASKS_KEY = 'downloads'
const WORKS_KEY = 'download-works'
const ACTIVE_POLL_MS = 1000
const IDLE_POLL_MS = 15_000
const DEFAULT_SETTINGS: DownloadSettings = { wifiOnly: true, concurrency: 2 }
export const DOWNLOAD_CONCURRENCY: readonly number[] = [1, 2, 3]
const RUNNING: DownloadState[] = ['resolving', 'downloading']

export function downloadId(workId: string, episode: number, episodeKey?: string) {
  return 'd' + md5Hex(`${workId}\n${episode}\n${episodeKey ?? ''}`).slice(0, 24)
}

const nativeErrors: Record<string, string> = {
  network: extra.downloadErrorNetwork,
  storage: extra.downloadErrorStorage,
  unsupported: extra.downloadErrorUnsupported,
}

const knownResolveErrors = new Set<string>([extra.sourceUnavailable, extra.drpyAccessDenied, extra.drpyMissingDetail,
  extra.episodeLoginRequired, extra.noEpisode, extra.notFound, extra.linesUnavailable, extra.customRouteNoneEnabled])

function resolveError(error: unknown) {
  if (error instanceof Error && knownResolveErrors.has(error.message)) return error.message
  if (error instanceof Error && error.message === extra.linesExhausted) return extra.linesUnavailable
  return extra.downloadErrorResolve
}

/** Only what the downloads list and an offline watch page need. */
function snapshotWork(item: MediaItem, poster: string | null): MediaItem {
  return {
    id: item.id, type: item.type, title: item.title, genres: item.genres.slice(0, 3), poster, backdrop: null,
    ...(item.originalTitle ? { originalTitle: item.originalTitle } : {}),
    ...(item.year ? { year: item.year } : {}),
    ...(item.region ? { region: item.region } : {}),
    ...(item.score ? { score: item.score } : {}),
    ...(item.episodes ? { episodes: item.episodes } : {}),
    ...(item.totalEpisodes ? { totalEpisodes: item.totalEpisodes } : {}),
    ...(item.episodeNumbers ? { episodeNumbers: item.episodeNumbers } : {}),
    ...(item.episodeKeys ? { episodeKeys: item.episodeKeys } : {}),
    ...(item.episodeTitles ? { episodeTitles: item.episodeTitles } : {}),
    ...(item.unit ? { unit: item.unit } : {}),
    ...(item.synopsis ? { synopsis: item.synopsis } : {}),
  }
}

function parseTasks(raw: string | null): SavedTasks {
  if (!raw) return { version: 1, tasks: [], settings: { ...DEFAULT_SETTINGS } }
  try {
    const value = JSON.parse(raw) as Partial<SavedTasks>
    const settings = { ...DEFAULT_SETTINGS, ...value.settings }
    if (!DOWNLOAD_CONCURRENCY.includes(settings.concurrency)) settings.concurrency = DEFAULT_SETTINGS.concurrency
    const tasks = Array.isArray(value.tasks) ? value.tasks.filter(task => task && typeof task.id === 'string' && typeof task.workId === 'string') : []
    return { version: 1, tasks, settings }
  } catch {
    return { version: 1, tasks: [], settings: { ...DEFAULT_SETTINGS } }
  }
}

function parseWorks(raw: string | null): MediaItem[] {
  if (!raw) return []
  try {
    const value = JSON.parse(raw) as Partial<SavedWorks>
    return Array.isArray(value.works) ? value.works.filter(work => work && typeof work.id === 'string') : []
  } catch {
    return []
  }
}

export function createMobileDownloads(deps: DownloadDeps): MobileDownloads {
  const now = deps.now ?? Date.now
  const setTimer = deps.setTimer ?? ((callback, ms) => { const id = setTimeout(callback, ms); return () => clearTimeout(id) })
  const listeners = new Set<(snapshot: DownloadSnapshot) => void>()
  let tasks: SavedTask[] = []
  let works: MediaItem[] = []
  let settings: DownloadSettings = { ...DEFAULT_SETTINGS }
  let storage = { used: 0, free: 0 }
  let network: DownloadNetwork = 'unknown'
  let loading: Promise<void> | undefined
  let queue: Promise<unknown> = Promise.resolve()
  let cancelPoll: (() => void) | undefined
  let keptAlive = -1
  const live = new Map<string, { bytes: number; at: number; speed: number; totalBytes?: number }>()
  const playable = new Map<string, boolean>()

  function run<T>(action: () => Promise<T>): Promise<T> {
    const result = queue.then(action)
    queue = result.catch(() => {})
    return result
  }

  const blocked = (): DownloadSnapshot['blocked'] => {
    if (network === 'none' || !deps.online()) return 'offline'
    if (settings.wifiOnly && network === 'cellular') return 'wifi'
    return undefined
  }

  const snapshot = (): DownloadSnapshot => ({
    works: works.map(work => ({ ...work })),
    tasks: tasks.map(({ media: _media, ...task }) => {
      const metrics = live.get(task.id)
      return {
        ...task,
        ...(metrics?.totalBytes ? { totalBytes: metrics.totalBytes } : {}),
        ...(task.state === 'downloading' && metrics ? { speed: metrics.speed } : {}),
        ...(task.state === 'done' || playable.get(task.id) ? { playable: true } : {}),
      }
    }),
    settings: { ...settings },
    storage: { ...storage },
    network,
    blocked: blocked(),
  })

  const emit = () => {
    const value = snapshot()
    for (const listener of listeners) {
      try { listener(value) } catch { /* A broken view must not stop the queue. */ }
    }
  }

  const saveTasks = () => deps.store.write(TASKS_KEY, JSON.stringify({ version: 1, tasks, settings } satisfies SavedTasks))
  const saveWorks = () => deps.store.write(WORKS_KEY, JSON.stringify({ version: 1, works } satisfies SavedWorks))

  function applyNative(status: NativeStatus) {
    storage = { used: status.used, free: status.free }
    network = status.network
    let changed = false
    for (const task of tasks) {
      const native = status.tasks[task.id]
      if (task.state === 'done') {
        if (!native || native.state !== 'done') {
          task.state = 'failed'
          task.error = extra.downloadErrorMissing
          task.progress = 0
          changed = true
        } else task.bytes = native.bytes
        continue
      }
      if (!native) {
        // The shell restarted under a running copy; it is picked up again from its files.
        if (task.state === 'downloading') { task.state = 'queued'; changed = true }
        continue
      }
      task.bytes = native.bytes
      if (native.total > 0) task.progress = Math.min(1, native.done / native.total)
      playable.set(task.id, native.state === 'done' || Boolean(native.playable))
      noteProgress(task, native)
      if (native.state === 'done') {
        task.state = 'done'
        task.progress = 1
        task.doneAt = now()
        delete task.error
        changed = true
      } else if (native.state === 'failed' && task.state === 'downloading') {
        task.state = 'failed'
        task.error = nativeErrors[native.error ?? ''] ?? extra.downloadFailed
        changed = true
      } else if (native.state === 'partial' && task.state === 'downloading') {
        task.state = 'queued'
        changed = true
      }
    }
    for (const id of [...live.keys()]) {
      if (!tasks.some(task => task.id === id && task.state === 'downloading')) live.delete(id)
    }
    for (const id of [...playable.keys()]) {
      if (!tasks.some(task => task.id === id)) playable.delete(id)
    }
    return changed
  }

  function estimateTotal(task: SavedTask, native: NativeTask) {
    if (native.total <= 0 || native.bytes <= 0) return undefined
    const mp4 = task.media?.format === 'mp4' || native.done === native.bytes
    if (mp4) return Math.max(native.total, native.bytes)
    if (native.done <= 0) return undefined
    return Math.max(native.bytes, Math.round(native.bytes * native.total / native.done))
  }

  function noteProgress(task: SavedTask, native: NativeTask) {
    if (task.state !== 'downloading') {
      live.delete(task.id)
      return
    }
    const at = now()
    const previous = live.get(task.id)
    let speed = previous?.speed ?? 0
    if (previous && at > previous.at) {
      const instant = Math.max(0, (native.bytes - previous.bytes) * 1000 / (at - previous.at))
      speed = previous.speed > 0 ? previous.speed * 0.5 + instant * 0.5 : instant
    }
    live.set(task.id, { bytes: native.bytes, at, speed, totalBytes: estimateTotal(task, native) })
  }

  async function load() {
    loading ??= (async () => {
      const [rawTasks, rawWorks] = await Promise.all([deps.store.read(TASKS_KEY), deps.store.read(WORKS_KEY)])
      const saved = parseTasks(rawTasks)
      settings = saved.settings
      works = parseWorks(rawWorks)
      tasks = saved.tasks.map(task => RUNNING.includes(task.state) ? { ...task, state: 'queued' } : task)
      try {
        if (applyNative(await deps.host.status())) await saveTasks()
      } catch { /* The status is read again by the next poll. */ }
    })().catch(error => {
      loading = undefined
      throw error
    })
    return loading
  }

  async function syncKeepAlive() {
    const active = tasks.filter(task => task.state === 'queued' || RUNNING.includes(task.state)).length
    if (active === keptAlive) return
    keptAlive = active
    await deps.host.keepAlive(active).catch(() => {})
  }

  async function startTask(task: SavedTask) {
    task.state = 'resolving'
    delete task.error
    await saveTasks()
    emit()
    let playback: Playback
    try {
      playback = await deps.resolve({ ...task })
    } catch (error) {
      await run(async () => {
        if (!tasks.includes(task) || task.state !== 'resolving') return
        task.state = 'failed'
        task.error = resolveError(error)
        await saveTasks()
        emit()
        pump()
      })
      return
    }
    await run(async () => {
      if (!tasks.includes(task) || task.state !== 'resolving') return
      if (blocked()) {
        task.state = 'queued'
        await saveTasks()
        emit()
        return
      }
      task.media = {
        format: playback.format, quality: playback.quality, duration: playback.duration,
        durationSource: playback.durationSource, intro: playback.intro, outro: playback.outro,
      }
      if (playback.quality) task.quality = playback.quality
      try {
        await deps.host.start(task.id, playback.url, playback.format)
        task.state = 'downloading'
      } catch {
        task.state = 'failed'
        task.error = extra.downloadFailed
      }
      await saveTasks()
      emit()
      schedulePoll(0)
    })
  }

  /** Starts queued tasks up to the chosen concurrency. Call inside `run`. */
  function pump() {
    const reason = blocked()
    if (reason) {
      for (const task of tasks) {
        if (task.state !== 'downloading') continue
        task.state = 'queued'
        void deps.host.stop(task.id).catch(() => {})
      }
    } else {
      let running = tasks.filter(task => RUNNING.includes(task.state)).length
      for (const task of tasks) {
        if (running >= settings.concurrency) break
        if (task.state !== 'queued') continue
        running++
        void startTask(task).catch(() => {})
      }
    }
    void syncKeepAlive()
    schedulePoll()
  }

  function schedulePoll(delay?: number) {
    cancelPoll?.()
    cancelPoll = undefined
    const active = tasks.some(task => RUNNING.includes(task.state))
    const waiting = tasks.some(task => task.state === 'queued')
    if (!active && !waiting) return
    cancelPoll = setTimer(() => {
      cancelPoll = undefined
      void run(poll)
    }, delay ?? (active ? ACTIVE_POLL_MS : IDLE_POLL_MS))
  }

  async function poll() {
    try {
      const changed = applyNative(await deps.host.status())
      if (changed) await saveTasks()
    } catch { /* Try again on the next tick. */ }
    pump()
    emit()
  }

  async function pausing(ids: string[]) {
    for (const task of tasks) {
      if (!ids.includes(task.id) || task.state === 'done' || task.state === 'failed') continue
      if (task.state === 'downloading') await deps.host.stop(task.id).catch(() => {})
      task.state = 'paused'
    }
  }

  async function fetchPoster(item: MediaItem) {
    if (!item.poster) return
    const poster = await deps.host.poster(item.poster).catch(() => null)
    if (!poster) return
    await run(async () => {
      const work = works.find(entry => entry.id === item.id)
      if (!work) return
      work.poster = poster
      await saveWorks()
      emit()
    })
  }

  const api: MobileDownloads = {
    get: () => run(async () => {
      await load()
      pump()
      return snapshot()
    }),
    subscribe: listener => {
      listeners.add(listener)
      return () => { listeners.delete(listener) }
    },
    add: (item, episodes, quality) => run(async () => {
      await load()
      let work = works.find(entry => entry.id === item.id)
      const fresh = !work
      // Refresh the catalogue fields with every add; keep the saved poster.
      const next = snapshotWork(item, work?.poster?.startsWith('data:') ? work.poster : null)
      works = [next, ...works.filter(entry => entry.id !== item.id)]
      work = next
      for (const { episode, key } of episodes) {
        const id = downloadId(item.id, episode, key)
        const existing = tasks.find(task => task.id === id)
        if (existing) {
          if (existing.state === 'paused' || existing.state === 'failed') {
            existing.state = 'queued'
            existing.quality = quality
            delete existing.error
          }
          continue
        }
        tasks.push({
          id, workId: item.id, episode, ...(key ? { episodeKey: key } : {}), quality,
          state: 'queued', progress: 0, bytes: 0, addedAt: now(),
        })
      }
      await saveWorks()
      await saveTasks()
      pump()
      emit()
      if (fresh || !work.poster) void fetchPoster(item)
    }),
    pause: ids => run(async () => {
      await load()
      await pausing(ids)
      await saveTasks()
      pump()
      emit()
    }),
    resume: ids => run(async () => {
      await load()
      for (const task of tasks) {
        if (!ids.includes(task.id) || (task.state !== 'paused' && task.state !== 'failed')) continue
        task.state = 'queued'
        delete task.error
      }
      await saveTasks()
      pump()
      emit()
    }),
    remove: ids => run(async () => {
      await load()
      await pausing(ids)
      await deps.host.remove(ids)
      tasks = tasks.filter(task => !ids.includes(task.id))
      const kept = new Set(tasks.map(task => task.workId))
      const before = works.length
      works = works.filter(work => kept.has(work.id))
      await saveTasks()
      if (works.length !== before) await saveWorks()
      try { applyNative(await deps.host.status()) } catch { /* Refreshed by the next poll. */ }
      pump()
      emit()
    }),
    configure: patch => run(async () => {
      await load()
      settings = { ...settings, ...patch }
      if (!DOWNLOAD_CONCURRENCY.includes(settings.concurrency)) settings.concurrency = DEFAULT_SETTINGS.concurrency
      // Lowering the limit pauses the newest copies first; they continue when a slot frees.
      const running = tasks.filter(task => RUNNING.includes(task.state))
      for (const task of running.slice(settings.concurrency)) {
        if (task.state === 'downloading') await deps.host.stop(task.id).catch(() => {})
        task.state = 'queued'
      }
      await saveTasks()
      pump()
      emit()
    }),
    offlinePlayback: async (workId, episode, episodeKey, partial = false) => {
      await run(load)
      const task = tasks.find(entry => entry.workId === workId && entry.episode === episode &&
        (!episodeKey || !entry.episodeKey || entry.episodeKey === episodeKey) &&
        (entry.state === 'done' || (partial && playable.get(entry.id))))
      if (!task?.media) return undefined
      return {
        url: deps.host.address(task.id, task.media.format),
        format: task.media.format,
        candidateId: OFFLINE_CANDIDATE + task.id,
        ...(task.state === 'done' ? {} : { partial: true }),
        ...(task.media.quality ? { quality: task.media.quality } : {}),
        ...(task.media.duration !== undefined ? { duration: task.media.duration, durationSource: task.media.durationSource } : {}),
        ...(task.media.intro ? { intro: task.media.intro } : {}),
        ...(task.media.outro !== undefined ? { outro: task.media.outro } : {}),
      }
    },
    work: async workId => {
      await run(load)
      const work = works.find(entry => entry.id === workId)
      return work && { ...work }
    },
    offlineAvailability: async workId => {
      await run(load)
      const work = works.find(entry => entry.id === workId)
      const numbers = [...new Set(tasks.filter(task => task.workId === workId && task.state === 'done').map(task => task.episode))].sort((a, b) => a - b)
      if (!work || !numbers.length) return undefined
      if (!work.episodes) return {}
      const last = numbers[numbers.length - 1]!
      const contiguous = numbers.every((number, index) => number === index + 1)
      return {
        episodes: last,
        ...(contiguous ? {} : { episodeNumbers: numbers }),
        ...(work.episodeTitles ? { episodeTitles: work.episodeTitles } : {}),
        ...(work.episodeKeys ? { episodeKeys: work.episodeKeys } : {}),
      }
    },
  }

  const wake = () => { void run(async () => { await load(); await poll() }) }
  if (typeof window !== 'undefined') {
    window.addEventListener('online', wake)
    window.addEventListener('offline', wake)
  }
  // Pick up copies that were queued or running when the app last closed.
  void run(async () => { await load(); pump(); emit() }).catch(() => {})
  return api
}