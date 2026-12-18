import fs from 'node:fs'
import path from 'node:path'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'
import { defineConfig, type Plugin } from 'vitest/config'

const IGNORED_WORKBENCH_DIRS = new Set([
  'fluidsynth',
  'soundfonts',
  '__pycache__',
  'tmp_render',
  'node_modules',
])

const KNOWN_SOURCE_LABELS: Record<string, string> = {
  gm_wavs: 'MuseScore General',
  gm_wavs_windows: 'Windows GS Synth',
}

function gmWorkbenchDevPlugin(): Plugin {
  const rootDir = import.meta.dirname
  const workbenchDir = path.join(rootDir, '.workbench')
  const defaultCatalogPath = path.join(rootDir, 'src', 'core', 'fm', 'gmWorkbenchCatalog.json')
  const releasedPresetsPath = path.join(rootDir, 'src', 'core', 'fm', 'releasedFmPresets.json')

  const isSafeSourceId = (sourceId: string): boolean =>
    /^[a-zA-Z0-9_-]+$/.test(sourceId) && !IGNORED_WORKBENCH_DIRS.has(sourceId)

  const resolveCatalogPath = (sourceId: string): string => {
    if (sourceId === 'gm_wavs') return defaultCatalogPath
    if (sourceId === 'gm_wavs_windows') {
      return path.join(workbenchDir, 'gmWorkbenchCatalog.windows.json')
    }
    return path.join(workbenchDir, `gmWorkbenchCatalog.${sourceId}.json`)
  }

  const readJsonSafe = <T,>(filePath: string): T | null => {
    try {
      if (!fs.existsSync(filePath)) return null
      return JSON.parse(fs.readFileSync(filePath, 'utf8')) as T
    } catch {
      return null
    }
  }

  const createDefaultTone = (name: string) => ({
    id: 0,
    name,
    alg: 4,
    fb: 2,
    ops: [
      { tl: 24, ar: 31, d1r: 10, d1l: 4, d2r: 2, rr: 7, mul: 2, dt1: 0, dt2: 0, ks: 0, ame: false },
      { tl: 0, ar: 31, d1r: 8, d1l: 3, d2r: 2, rr: 7, mul: 1, dt1: 0, dt2: 0, ks: 0, ame: false },
      { tl: 127, ar: 31, d1r: 0, d1l: 0, d2r: 0, rr: 15, mul: 1, dt1: 0, dt2: 0, ks: 0, ame: false },
      { tl: 127, ar: 31, d1r: 0, d1l: 0, d2r: 0, rr: 15, mul: 1, dt1: 0, dt2: 0, ks: 0, ame: false },
    ],
  })

  const buildMergedCatalogForSource = (sourceId: string) => {
    const catalogPath = resolveCatalogPath(sourceId)
    const rawCatalog = readJsonSafe<{
      version?: number
      generatedAt?: string
      items?: Array<Record<string, unknown>>
    }>(catalogPath)
    const existingItems = Array.isArray(rawCatalog?.items) ? rawCatalog.items : []

    const wavDir = path.join(workbenchDir, sourceId)
    const wavFiles = fs.existsSync(wavDir)
      ? fs
          .readdirSync(wavDir, { withFileTypes: true })
          .filter((d) => d.isFile() && d.name.toLowerCase().endsWith('.wav'))
          .map((d) => d.name)
          .sort((a, b) => a.localeCompare(b))
      : []

    if (wavFiles.length === 0) {
      return {
        version: rawCatalog?.version ?? 1,
        generatedAt: rawCatalog?.generatedAt ?? '',
        sourceId,
        items: existingItems,
      }
    }

    const existingByWav = new Map<string, Record<string, unknown>>()
    for (const item of existingItems) {
      if (typeof item.wavFile === 'string') {
        existingByWav.set(item.wavFile, item)
      }
    }

    const manifestRaw = readJsonSafe<Array<Record<string, unknown>>>(
      path.join(workbenchDir, 'manifest.json'),
    )
    const manifestByWav = new Map<string, Record<string, unknown>>()
    if (Array.isArray(manifestRaw)) {
      for (const m of manifestRaw) {
        if (typeof m.wavFile === 'string') manifestByWav.set(m.wavFile, m)
      }
    }

    const mergedItems = [...existingItems]
    let customProgramIdx = 0
    for (const wavFile of wavFiles) {
      if (existingByWav.has(wavFile)) continue
      const meta = manifestByWav.get(wavFile)
      const baseName =
        typeof meta?.name === 'string'
          ? meta.name
          : wavFile.replace(/\.wav$/i, '').replace(/[_-]+/g, ' ').trim()
      const defaultTone = createDefaultTone(baseName)
      mergedItems.push({
        key: typeof meta?.key === 'string' ? meta.key : `wav-${wavFile}`,
        kind: meta?.kind === 'drum' ? 'drum' : 'melodic',
        program: typeof meta?.program === 'number' ? meta.program : customProgramIdx++,
        midiNote: typeof meta?.midiNote === 'number' ? meta.midiNote : 60,
        name: baseName,
        category: typeof meta?.category === 'string' ? meta.category : 'Custom WAV',
        wavFile,
        envelopeKind: meta?.envelopeKind === 'sustain' ? 'sustain' : 'decay',
        keyOffMs: typeof meta?.keyOffMs === 'number' ? meta.keyOffMs : 850,
        targetHz: 261.63,
        status: 'todo',
        review: 'none',
        presetEnabled: false,
        released: false,
        similarity: 0,
        estimatedTone: defaultTone,
        editedTone: defaultTone,
      })
    }

    return {
      version: rawCatalog?.version ?? 1,
      generatedAt: rawCatalog?.generatedAt ?? '',
      sourceId,
      items: mergedItems,
    }
  }

  const isItemReleasedRaw = (item: Record<string, unknown>): boolean => {
    if (typeof item.released === 'boolean') return item.released
    return item.status === 'done' && Boolean(item.presetEnabled)
  }

  const listSources = () => {
    if (!fs.existsSync(workbenchDir)) return []
    const dirs = fs
      .readdirSync(workbenchDir, { withFileTypes: true })
      .filter((d) => d.isDirectory() && isSafeSourceId(d.name))
      .map((d) => d.name)

    const priority = new Map<string, number>([
      ['gm_wavs', 0],
      ['gm_wavs_windows', 1],
    ])
    dirs.sort((a, b) => {
      const pa = priority.get(a) ?? 99
      const pb = priority.get(b) ?? 99
      return pa !== pb ? pa - pb : a.localeCompare(b)
    })

    const sources: Array<Record<string, unknown>> = []
    for (const dirName of dirs) {
      const dirPath = path.join(workbenchDir, dirName)
      const wavCount = fs
        .readdirSync(dirPath, { withFileTypes: true })
        .filter((f) => f.isFile() && f.name.toLowerCase().endsWith('.wav')).length
      if (wavCount === 0) continue

      const catalogPath = resolveCatalogPath(dirName)
      const catalog = readJsonSafe<{ items?: Array<Record<string, unknown>> }>(catalogPath)
      const items = Array.isArray(catalog?.items) ? catalog.items : []
      let releasedCount = 0
      let okCount = 0
      for (const it of items) {
        if (isItemReleasedRaw(it)) releasedCount++
        if (it.review === 'ok') okCount++
      }

      sources.push({
        id: dirName,
        label: KNOWN_SOURCE_LABELS[dirName] ?? dirName,
        wavDirName: dirName,
        wavCount,
        hasCatalog: fs.existsSync(catalogPath),
        itemCount: items.length || wavCount,
        okCount,
        releasedCount,
      })
    }
    return sources
  }

  const readJsonBody = (req: NodeJS.ReadableStream): Promise<unknown> =>
    new Promise((resolve, reject) => {
      const chunks: Buffer[] = []
      req.on('data', (c: Buffer) => chunks.push(c))
      req.on('end', () => {
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')))
        } catch (err) {
          reject(err)
        }
      })
      req.on('error', reject)
    })

  return {
    name: 'gm-workbench-dev-plugin',
    configureServer(server) {
      // WAV 音源ソース一覧
      server.middlewares.use('/__gm_workbench/sources', (req, res) => {
        if (req.method !== 'GET') {
          res.statusCode = 405
          res.end('Method Not Allowed')
          return
        }
        res.setHeader('Content-Type', 'application/json')
        res.setHeader('Cache-Control', 'no-store')
        res.end(JSON.stringify({ sources: listSources() }))
      })

      // リリース済み統合プリセット JSON の取得 / 保存
      server.middlewares.use('/__gm_workbench/released', async (req, res) => {
        if (req.method === 'GET') {
          const data = readJsonSafe<Record<string, unknown>>(releasedPresetsPath) ?? {
            version: 1,
            updatedAt: '',
            presets: [],
          }
          res.setHeader('Content-Type', 'application/json')
          res.setHeader('Cache-Control', 'no-store')
          res.end(JSON.stringify(data))
          return
        }
        if (req.method === 'POST') {
          try {
            const parsed = await readJsonBody(req)
            fs.mkdirSync(path.dirname(releasedPresetsPath), { recursive: true })
            fs.writeFileSync(releasedPresetsPath, JSON.stringify(parsed, null, 2), 'utf8')
            res.setHeader('Content-Type', 'application/json')
            res.end(JSON.stringify({ ok: true }))
          } catch (err) {
            res.statusCode = 400
            res.end(String(err))
          }
          return
        }
        res.statusCode = 405
        res.end('Method Not Allowed')
      })

      // WAV ファイル配信 (?source=<sourceId>&file=<wavFile> または /<wavFile>)
      server.middlewares.use('/__gm_workbench/wav', (req, res, next) => {
        const parsedUrl = new URL(req.url || '/', 'http://localhost')
        const sourceId = parsedUrl.searchParams.get('source') || 'gm_wavs'
        const fileParam = parsedUrl.searchParams.get('file')
        const rawPathName = decodeURIComponent(parsedUrl.pathname.replace(/^\/+/, ''))
        const rawName = fileParam ?? rawPathName
        const safeName = path.basename(rawName)

        if (!isSafeSourceId(sourceId) || !safeName || safeName !== rawName) {
          res.statusCode = 400
          res.end('Invalid parameters')
          return
        }

        const filePath = path.join(workbenchDir, sourceId, safeName)
        if (!fs.existsSync(filePath)) {
          next()
          return
        }
        res.setHeader('Content-Type', 'audio/wav')
        res.setHeader('Cache-Control', 'no-store')
        fs.createReadStream(filePath).pipe(res)
      })

      // カタログ取得 / 保存 (?source=<sourceId>)
      server.middlewares.use('/__gm_workbench/catalog', async (req, res) => {
        const parsedUrl = new URL(req.url || '/', 'http://localhost')
        const sourceId = parsedUrl.searchParams.get('source') || 'gm_wavs'
        if (!isSafeSourceId(sourceId)) {
          res.statusCode = 400
          res.end('Invalid sourceId')
          return
        }

        if (req.method === 'GET') {
          const catalog = buildMergedCatalogForSource(sourceId)
          res.setHeader('Content-Type', 'application/json')
          res.setHeader('Cache-Control', 'no-store')
          res.end(JSON.stringify(catalog))
          return
        }
        if (req.method === 'POST') {
          try {
            const parsed = await readJsonBody(req)
            const catalogPath = resolveCatalogPath(sourceId)
            fs.mkdirSync(path.dirname(catalogPath), { recursive: true })
            fs.writeFileSync(catalogPath, JSON.stringify(parsed, null, 2), 'utf8')
            res.setHeader('Content-Type', 'application/json')
            res.end(JSON.stringify({ ok: true }))
          } catch (err) {
            res.statusCode = 400
            res.end(String(err))
          }
          return
        }
        res.statusCode = 405
        res.end('Method Not Allowed')
      })
    },
  }
}

// https://vite.dev/config/
export default defineConfig({
  // GitHub Pages (https://hiromsa.github.io/mz1500-sound-ide-web/) 向けのサブパス設定
  base: '/mz1500-sound-ide-web/',
  assetsInclude: ['**/*.wasm'],
  optimizeDeps: {
    exclude: ['tetorica-fm2612'],
  },
  plugins: [react(), tailwindcss(), gmWorkbenchDevPlugin()],
  test: {
    // 単体テストは src/ 配下のみを対象とする。
    // tools/qdf-probe の実測プローブ (.qdf / .bin を tools/cs-probe/out/ へ書き込む) は
    // `npm run test:probe` で明示実行する (vitest.probe.config.ts)。
    include: ['src/**/*.test.{ts,tsx}'],
  },
})
