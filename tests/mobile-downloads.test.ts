import { describe, expect, it } from 'vitest'
import { extra } from '../src/copy.extra'
import type { MediaItem, Playback } from '../src/contract/types'
import { createMobileDownloads, downloadId, OFFLINE_CANDIDATE, type NativeStatus, type NativeTask, type OfflineHost } from '../src/mobile/downloads'
import type { DownloadTask } from '../src/shared/api'

const series: MediaItem = {
  id: 'show', type: 'tv', title: 'Show', genres: ['剧情'], poster: 'http://127.0.0.1:1/__panda/img/t?u=x', backdrop: null,
  episodes: 3,
}
const movie: MediaItem = { id: 'film', type: 'movie', title: 'Film', genres: [], poster: null, backdrop: null }

function setup(options: { network?: NativeStatus['network']; saved?: Record<string, string>; resolve?: (task: DownloadTask) => Promise<Playback> } = {}) {
  const native: Record<string, NativeTask> = {}
  const calls: string[] = []
  const store = new Map(Object.entries(options.saved ?? {}))
  let timer: (() => void) | undefined
  let clock = 1000
  const status = { network: options.network ?? 'wifi' as NativeStatus['network'] }
  const host: OfflineHost = {
    status: async () => ({ tasks: structuredClone(native), used: 10, free: 1000, network: status.network }),
    start: async (id, url, format) => { calls.push(`start ${id} ${url} ${format}`); native[id] = { state: 'running', done: 0, total: 4, bytes: 0 } },
    stop: async id => { calls.push(`stop ${id}`); if (native[id]) native[id].state = 'partial' },
    remove: async ids => { calls.push(`remove ${ids.join(',')}`); for (const id of ids) delete native[id] },
    keepAlive: async active => { calls.push(`keepalive ${active}`) },
    address: (id, format) => `http://127.0.0.1:1/__panda/offline/t/${id}/${format === 'mp4' ? 'media.mp4' : 'index.m3u8'}`,
    poster: async () => 'data:image/png;base64,AA==',
  }
  const downloads = createMobileDownloads({
    host,
    store: { read: async key => store.get(key) ?? null, write: async (key, value) => { store.set(key, value) } },
    resolve: options.resolve ?? (async task => ({ url: `http://127.0.0.1:1/__panda/playlist/t/${task.episode}.m3u8`, format: 'hls', quality: '1080P', duration: 1200 })),
    online: () => true,
    now: () => clock,
    setTimer: callback => { timer = callback; return () => { if (timer === callback) timer = undefined } },
  })
  const settle = async () => {
    for (let i = 0; i < 20; i++) await new Promise(resolve => setTimeout(resolve, 0))
    return downloads.get()
  }
  const tick = async (advance = 1000) => {
    clock += advance
    const callback = timer
    timer = undefined
    callback?.()
    return settle()
  }
  return { downloads, native, calls, store, status, settle, tick }
}

describe('mobile downloads', () => {
  it('queues episodes and starts no more than the chosen concurrency', async () => {
    const { downloads, calls, settle } = setup()
    await downloads.add(series, [{ episode: 1 }, { episode: 2 }, { episode: 3 }], '1080P')
    const snapshot = await settle()
    expect(snapshot.tasks.map(task => task.state)).toEqual(['downloading', 'downloading', 'queued'])
    expect(calls.filter(call => call.startsWith('start'))).toEqual([
      `start ${downloadId('show', 1)} http://127.0.0.1:1/__panda/playlist/t/1.m3u8 hls`,
      `start ${downloadId('show', 2)} http://127.0.0.1:1/__panda/playlist/t/2.m3u8 hls`,
    ])
    expect(snapshot.works[0]?.poster).toBe('data:image/png;base64,AA==')
    expect(calls).toContain('keepalive 3')
  })

  it('finishes a copy and plays it offline', async () => {
    const { downloads, native, tick, settle } = setup()
    await downloads.add(series, [{ episode: 2 }], '1080P')
    await settle()
    const id = downloadId('show', 2)
    native[id] = { state: 'running', done: 2, total: 4, bytes: 512 }
    expect((await tick()).tasks[0]).toMatchObject({ state: 'downloading', progress: 0.5, bytes: 512, totalBytes: 1024 })
    native[id] = { state: 'done', done: 4, total: 4, bytes: 2048 }
    expect((await tick()).tasks[0]).toMatchObject({ state: 'done', progress: 1, bytes: 2048 })

    const playback = await downloads.offlinePlayback('show', 2)
    expect(playback).toMatchObject({
      url: `http://127.0.0.1:1/__panda/offline/t/${id}/index.m3u8`, format: 'hls', candidateId: OFFLINE_CANDIDATE + id, duration: 1200,
    })
    expect(await downloads.offlinePlayback('show', 1)).toBeUndefined()
    expect(await downloads.offlinePlayback('show', 2, undefined, true)).toMatchObject({ candidateId: OFFLINE_CANDIDATE + id })
    expect(await downloads.offlineAvailability('show')).toEqual({ episodes: 2, episodeNumbers: [2] })
    expect((await downloads.work('show'))?.title).toBe('Show')
  })

  it('waits for Wi-Fi when the copies are limited to it', async () => {
    const { downloads, calls, status, tick, settle } = setup({ network: 'cellular' })
    await downloads.get()
    await settle()
    await downloads.add(movie, [{ episode: 1 }], '720P')
    let snapshot = await tick()
    expect(snapshot.blocked).toBe('wifi')
    expect(snapshot.tasks[0]?.state).toBe('queued')
    expect(calls.some(call => call.startsWith('start'))).toBe(false)

    status.network = 'wifi'
    snapshot = await tick()
    expect(snapshot.blocked).toBeUndefined()
    expect(snapshot.tasks[0]?.state).toBe('downloading')
  })

  it('pauses, resumes and removes copies', async () => {
    const { downloads, calls, settle } = setup()
    await downloads.add(series, [{ episode: 1 }], '1080P')
    await settle()
    const id = downloadId('show', 1)
    await downloads.pause([id])
    expect(calls).toContain(`stop ${id}`)
    expect((await downloads.get()).tasks[0]?.state).toBe('paused')

    await downloads.resume([id])
    expect((await settle()).tasks[0]?.state).toBe('downloading')

    await downloads.remove([id])
    const snapshot = await downloads.get()
    expect(calls).toContain(`remove ${id}`)
    expect(snapshot.tasks).toEqual([])
    expect(snapshot.works).toEqual([])
  })

  it('marks a copy failed when its source cannot be resolved, and retries it', async () => {
    let fail = true
    const { downloads, settle } = setup({
      resolve: async () => {
        if (fail) throw new Error(extra.sourceUnavailable)
        return { url: 'http://127.0.0.1:1/__panda/seg/t?u=x', format: 'mp4' }
      },
    })
    await downloads.add(movie, [{ episode: 1 }], '1080P')
    expect((await settle()).tasks[0]).toMatchObject({ state: 'failed', error: extra.sourceUnavailable })
    fail = false
    await downloads.resume([downloadId('film', 1)])
    expect((await settle()).tasks[0]?.state).toBe('downloading')
  })

  it('lowers the concurrency by pausing the newest running copies', async () => {
    const { downloads, calls, settle } = setup()
    await downloads.add(series, [{ episode: 1 }, { episode: 2 }], '1080P')
    await settle()
    await downloads.configure({ concurrency: 1 })
    const snapshot = await settle()
    expect(snapshot.settings.concurrency).toBe(1)
    expect(snapshot.tasks.map(task => task.state)).toEqual(['downloading', 'queued'])
    expect(calls).toContain(`stop ${downloadId('show', 2)}`)
  })

  it('plays a running copy once the cached prefix is playable', async () => {
    const { downloads, native, tick, settle } = setup()
    await downloads.add(series, [{ episode: 1 }], '1080P')
    await settle()
    const id = downloadId('show', 1)
    native[id] = { state: 'running', done: 1, total: 4, bytes: 128, playable: true }
    const snapshot = await tick()
    expect(snapshot.tasks[0]).toMatchObject({ state: 'downloading', playable: true })
    expect(await downloads.offlinePlayback('show', 1)).toBeUndefined()
    expect(await downloads.offlinePlayback('show', 1, undefined, true)).toMatchObject({
      url: `http://127.0.0.1:1/__panda/offline/t/${id}/index.m3u8`, format: 'hls', candidateId: OFFLINE_CANDIDATE + id, partial: true,
    })
    await downloads.pause([id])
    expect(await downloads.offlinePlayback('show', 1, undefined, true)).toMatchObject({ partial: true, candidateId: OFFLINE_CANDIDATE + id })
  })

  it('plays a saved playable copy while the source is being resolved again', async () => {
    const id = downloadId('show', 1)
    let release: ((value: Playback) => void) | undefined
    const saved = {
      downloads: JSON.stringify({
        version: 1,
        settings: { wifiOnly: false, concurrency: 1 },
        tasks: [{ id, workId: 'show', episode: 1, quality: '1080P', state: 'downloading', progress: 0.2, bytes: 128, addedAt: 1, media: { format: 'hls' } }],
      }),
      'download-works': JSON.stringify({ version: 1, works: [series] }),
    }
    const { downloads, native, settle } = setup({
      saved,
      resolve: () => new Promise(resolve => { release = resolve }),
    })
    native[id] = { state: 'running', done: 1, total: 4, bytes: 128, playable: true }
    const snapshot = await settle()
    expect(snapshot.tasks[0]).toMatchObject({ state: 'resolving', playable: true })
    expect(await downloads.offlinePlayback('show', 1)).toBeUndefined()
    expect(await downloads.offlinePlayback('show', 1, undefined, true)).toMatchObject({
      url: `http://127.0.0.1:1/__panda/offline/t/${id}/index.m3u8`, partial: true,
    })
    release?.({ url: 'http://127.0.0.1:1/__panda/playlist/t/1.m3u8', format: 'hls' })
  })

  it('reports the full size and per-second rate while a copy is running', async () => {
    const { downloads, native, tick, settle } = setup({
      resolve: async () => ({ url: 'http://127.0.0.1:1/__panda/seg/t?u=x', format: 'mp4' }),
    })
    await downloads.add(movie, [{ episode: 1 }], '1080P')
    await settle()
    const id = downloadId('film', 1)
    native[id] = { state: 'running', done: 256 * 1024, total: 1024 * 1024, bytes: 256 * 1024 }
    expect((await tick()).tasks[0]).toMatchObject({
      state: 'downloading', bytes: 256 * 1024, totalBytes: 1024 * 1024, speed: 0,
    })
    native[id] = { state: 'running', done: 512 * 1024, total: 1024 * 1024, bytes: 512 * 1024 }
    expect((await tick()).tasks[0]).toMatchObject({
      state: 'downloading', bytes: 512 * 1024, totalBytes: 1024 * 1024, speed: 256 * 1024,
    })
  })

  it('picks up saved copies and notices finished files that went missing', async () => {
    const done = downloadId('show', 1)
    const running = downloadId('show', 2)
    const saved = {
      downloads: JSON.stringify({
        version: 1,
        settings: { wifiOnly: false, concurrency: 1 },
        tasks: [
          { id: done, workId: 'show', episode: 1, quality: '1080P', state: 'done', progress: 1, bytes: 9, addedAt: 1, media: { format: 'hls' } },
          { id: running, workId: 'show', episode: 2, quality: '1080P', state: 'downloading', progress: 0.3, bytes: 3, addedAt: 2 },
        ],
      }),
      'download-works': JSON.stringify({ version: 1, works: [series] }),
    }
    const { settle } = setup({ saved })
    const snapshot = await settle()
    expect(snapshot.tasks.find(task => task.id === done)).toMatchObject({ state: 'failed', error: extra.downloadErrorMissing })
    expect(snapshot.tasks.find(task => task.id === running)?.state).toBe('downloading')
    expect(snapshot.settings).toEqual({ wifiOnly: false, concurrency: 1 })
  })
})
