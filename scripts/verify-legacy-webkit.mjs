import assert from 'node:assert/strict'
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { join, resolve } from 'node:path'

const { webkit } = createRequire(import.meta.url)(resolve(process.argv[2]))
const output = resolve('.tmp/legacy-webkit')
mkdirSync(output, { recursive: true })
const browser = await webkit.launch({ headless: true })
const results = []
const origin = 'http://127.0.0.1:29693'
try {
  for (const device of [
    { name: 'iPhone', platform: 'ios', width: 390, height: 844, form: 'phone' },
    { name: 'iPad-7', platform: 'ipados', width: 810, height: 1080, form: 'tablet' },
  ]) {
    const context = await browser.newContext({ viewport: { width: device.width, height: device.height }, isMobile: true, hasTouch: true })
    const page = await context.newPage()
    const errors = []
    page.on('pageerror', error => errors.push(error.message))
    const capabilities = await page.evaluate(() => {
      let lookbehind = false
      try { lookbehind = new RegExp('(?<=a)b').test('ab') } catch {}
      return { userAgent: navigator.userAgent, lookbehind, hasOwn: typeof Object.hasOwn === 'function' }
    })
    assert.equal(capabilities.lookbehind, false, 'The legacy engine must exercise the unsupported startup regular expression')
    await page.addInitScript(config => { window.__PANDA_NATIVE__ = config }, {
      token: 'legacy-fixture', origin, platform: device.platform, version: 'fixture', arch: 'arm64',
    })
    const files = new Map()
    await page.route('**/*', async route => {
      const request = route.request()
      const url = new URL(request.url())
      if (url.origin !== origin) return route.abort()
      if (url.pathname === '/__panda/config.json') return route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify({
        token: 'legacy-fixture', origin, platform: device.platform, version: 'fixture', arch: 'arm64',
      }) })
      if (url.pathname.startsWith('/__panda/storage/')) {
        const key = url.pathname
        if (request.method() === 'GET') return route.fulfill({ status: files.has(key) ? 200 : 404, body: files.get(key) ?? '' })
        files.set(key, request.postData() ?? '')
        return route.fulfill({ status: 204 })
      }
      if (url.pathname === '/__panda/fetch') return route.fulfill({ status: 200, contentType: 'application/json',
        body: JSON.stringify({ items: [], subject_collection_items: [], total: 0, count: 0, list: [] }) })
      if (url.pathname.startsWith('/__panda/img/')) return route.fulfill({ status: 404 })
      if (url.pathname.startsWith('/__panda/offline/')) {
        if (url.pathname === '/__panda/offline/status' && request.method() === 'GET') {
          return route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify({
            tasks: {}, used: 0, free: 8 * 1024 * 1024 * 1024, network: 'wifi',
          }) })
        }
        return route.fulfill({ status: request.method() === 'POST' ? 204 : 404 })
      }
      const file = url.pathname === '/' ? 'index.html' : url.pathname.substring(1)
      return route.fulfill({ path: resolve('dist-mobile', file) })
    })
    await page.goto(origin)
    await page.waitForSelector('.app', { timeout: 15000 })
    assert.equal(await page.$eval('.app', app => app.getAttribute('data-form-factor')), device.form)
    await page.screenshot({ path: join(output, device.name + '-home.png') })
    await page.goto(origin + '/#/settings')
    await page.waitForSelector('.page__title', { timeout: 15000 })
    await page.waitForSelector('.settings__body .switch', { timeout: 15000 })
    await page.waitForTimeout(350)
    assert.equal(await page.$eval('.page__title', title => title.textContent), '设置')
    const geometry = await page.evaluate(() => ({ viewport: innerWidth, page: document.documentElement.scrollWidth }))
    assert.ok(geometry.page <= geometry.viewport + 1, JSON.stringify(geometry))
    assert.deepEqual(errors, [])
    await page.screenshot({ path: join(output, device.name + '-settings.png') })
    results.push({ device, capabilities, geometry, errors })
    writeFileSync(join(output, 'results.json'), JSON.stringify(results, null, 2) + '\n')
    await context.close()
  }
} finally { await browser.close() }
console.log(JSON.stringify(results, null, 2))
