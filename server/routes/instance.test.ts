import { eq } from 'drizzle-orm'
import { beforeAll, describe, expect, it, vi } from 'vitest'
import { version } from '../../package.json'
import { createApp } from '../app'
import { config } from '../config'
import { createHash } from 'node:crypto'
import { bookings, settings } from '../db/schema'
import { companyNameFingerprint } from '../../shared/companyName'
import { getSetting, setSetting } from '../services/settings'
import { makeUser } from '../test/helpers'
import { db, initDbForTests } from '../test/db'

beforeAll(initDbForTests)

const app = createApp()
const TOKEN = 'm'.repeat(32)
const metrics = (headers: Record<string, string> = {}) => app.request('/api/metrics', { headers })
const setupBody = { organisation: 'Praxis Müller', name: 'Test Person', email: 'a@example.de', password: 'langes-passwort-1', timezone: 'Europe/Berlin', setupToken: config.setupToken }
const setup = () => app.request('/api/auth/setup', { method: 'POST', headers: { 'content-type': 'application/json', origin: config.publicUrl }, body: JSON.stringify(setupBody) })

describe('GET /api/metrics', () => {
  it('404 ohne Token-Konfiguration und bei zu kurzem Token', async () => {
    config.metricsToken = ''
    expect((await metrics({ authorization: 'Bearer ' })).status).toBe(404)
    config.metricsToken = 'kurz'
    expect((await metrics({ authorization: 'Bearer kurz' })).status).toBe(404)
  })

  it('401 ohne oder mit falschem Bearer', async () => {
    config.metricsToken = TOKEN
    expect((await metrics()).status).toBe(401)
    expect((await metrics({ authorization: `Bearer ${'x'.repeat(32)}` })).status).toBe(401)
    expect((await metrics({ authorization: TOKEN })).status).toBe(401)
  })

  it('200 mit richtigem Token: Form, Typen, keine Personendaten', async () => {
    config.metricsToken = TOKEN
    const r = await metrics({ authorization: `Bearer ${TOKEN}` })
    expect(r.status).toBe(200)
    expect(r.headers.get('cache-control')).toBe('no-store')
    expect(await r.json()).toEqual({ datenbank: 'erreichbar', aktivePersonen: 0, letzteAnmeldungAm: null, appVersion: version, organisationsnameStimmt: null, werte: { bookings_30d: 0, last_entry_at: null } })
  })

  it('zählt Personen und Buchungen der letzten 30 Tage', async () => {
    config.metricsToken = TOKEN
    const host = await makeUser('m@example.de')
    const base = { eventTypeId: 'e', hostId: host, startsAt: 'x', endsAt: 'x', guestName: 'G', guestEmail: 'g@example.de', guestTimezone: 'UTC', location: { type: 'none' }, status: 'confirmed' } as unknown as typeof bookings.$inferInsert
    const old = new Date(Date.now() - 40 * 86_400_000).toISOString()
    await db.$client.execute('PRAGMA foreign_keys = OFF')
    try {
      await db.insert(bookings).values([
        { ...base, id: 'b1', manageToken: 't1' },
        { ...base, id: 'b2', manageToken: 't2', createdAt: old },
        { ...base, id: 'b3', manageToken: 't3', status: 'cancelled' },
        { ...base, id: 'b4', manageToken: 't4', status: 'pending' },
      ])
    } finally {
      await db.$client.execute('PRAGMA foreign_keys = ON')
    }
    const j = await (await metrics({ authorization: `Bearer ${TOKEN}` })).json()
    expect(j.aktivePersonen).toBe(1)
    expect(j.werte.bookings_30d).toBe(2) // b1 + b4, nicht storniert, nicht älter als 30 Tage
    expect(j.werte.last_entry_at).toBe(new Date().toISOString().slice(0, 10))
  })
})

const fp = (name: string) => companyNameFingerprint(name, (v) => createHash('sha256').update(v, 'utf8').digest('hex'))
const auth = { authorization: `Bearer ${TOKEN}` }
const org = { name: 'Praxis Müller', street: 'Hauptstr.', houseNumber: '1', postalCode: '10115', city: 'Berlin', country: 'Deutschland', billingEmail: 'rechnung@example.de', vatId: 'DE123456789', updatedAt: '2026-12-01T10:00:00.000Z' }

describe('Namensabgleich in /api/metrics', () => {
  it('true, false und null (kein Name, fehlender oder kaputter Parameter)', async () => {
    config.metricsToken = TOKEN
    await db.delete(settings).where(eq(settings.key, 'organisation'))
    const ask = async (q = '') => (await (await app.request(`/api/metrics${q}`, { headers: auth })).json()).organisationsnameStimmt
    expect(await ask(`?nameAbdruck=${fp('Praxis Müller')}`)).toBeNull() // noch kein Name gespeichert
    await setSetting('organisation', org)
    expect(await ask(`?nameAbdruck=${fp('PRAXIS Mueller')}`)).toBe(true) // andere Schreibweise, gleicher Name
    expect(await ask(`?nameAbdruck=${fp('Praxis Meier')}`)).toBe(false)
    expect(await ask(`?nameAbdruck=${fp('Praxis Müller').toUpperCase()}`)).toBe(true) // Hex in Großbuchstaben
    await setSetting('organisation', { ...org, name: 'Praxis Mu\u0308ller' }) // Altbestand mit zerlegtem ü
    expect(await ask(`?nameAbdruck=${fp('Praxis Müller')}`)).toBe(true)
    await setSetting('organisation', org)
    expect(await ask()).toBeNull()
    expect(await ask('?nameAbdruck=kaputt')).toBeNull()
    await setSetting('organisation', { ...org, name: '株式会社' }) // nach der Normalisierung leer
    expect(await ask(`?nameAbdruck=${fp('株式会社')}`)).toBeNull()
    await setSetting('organisation', org)
    expect(await ask(`?nameAbdruck=${'a'.repeat(63)}`)).toBeNull()
  })
})

describe('GET /api/organisation', () => {
  const get = (headers: Record<string, string> = {}) => app.request('/api/organisation', { headers })

  it('404 ohne Token-Konfiguration, 401 ohne oder mit falschem Bearer', async () => {
    config.metricsToken = ''
    expect((await get(auth)).status).toBe(404)
    config.metricsToken = TOKEN
    const noAuth = await get()
    expect(noAuth.status).toBe(401)
    expect(noAuth.headers.get('cache-control')).toBe('no-store')
    expect((await get({ authorization: `Bearer ${'x'.repeat(32)}` })).status).toBe(401)
  })

  it('200 leer: alles null, nicht vollständig', async () => {
    config.metricsToken = TOKEN
    await db.delete(settings).where(eq(settings.key, 'organisation'))
    const r = await get(auth)
    expect(r.headers.get('cache-control')).toBe('no-store')
    expect(await r.json()).toEqual({ name: null, strasse: null, hausnummer: null, postleitzahl: null, ort: null, land: null, rechnungsEmail: null, ustIdNr: null, vollstaendig: false, geaendertAm: null })
  })

  it('200 voll; ohne Hausnummer und USt-IdNr. weiter vollständig, leere Felder null', async () => {
    config.metricsToken = TOKEN
    await setSetting('organisation', org)
    expect(await (await get(auth)).json()).toEqual({ name: 'Praxis Müller', strasse: 'Hauptstr.', hausnummer: '1', postleitzahl: '10115', ort: 'Berlin', land: 'Deutschland', rechnungsEmail: 'rechnung@example.de', ustIdNr: 'DE123456789', vollstaendig: true, geaendertAm: '2026-12-01T10:00:00.000Z' })
    await setSetting('organisation', { ...org, houseNumber: '', vatId: '' })
    expect(await (await get(auth)).json()).toMatchObject({ hausnummer: null, ustIdNr: null, vollstaendig: true })
    expect((await getSetting('organisation')).name).toBe('Praxis Müller')
  })
})

describe('GET /api/metrics bei Datenbankstörung', () => {
  it('200 mit datenbank=gestoert und leeren Werten', async () => {
    config.metricsToken = TOKEN
    const err = vi.spyOn(console, 'error').mockImplementation(() => {})
    const sel = vi.spyOn(db, 'select').mockImplementation(() => { throw new Error('kaputt') })
    const r = await metrics({ authorization: `Bearer ${TOKEN}` })
    sel.mockRestore()
    err.mockRestore()
    expect(r.status).toBe(200)
    expect(await r.json()).toMatchObject({ datenbank: 'gestoert', aktivePersonen: null, letzteAnmeldungAm: null, werte: { bookings_30d: null, last_entry_at: null } })
  })
})

describe('Einrichtung', () => {
  it('setup-status: true vor, false nach der Einrichtung; danach 410', async () => {
    // Die Metrik-Tests haben schon eine Person angelegt, darum den Zustand über die Einstellung herstellen
    await db.$client.execute('DELETE FROM bookings')
    await db.$client.execute('DELETE FROM users')
    await db.delete(settings).where(eq(settings.key, 'organisation'))
    const before = await app.request('/api/setup-status')
    expect(before.headers.get('cache-control')).toBe('no-store')
    expect(await before.json()).toEqual({ benoetigtSetup: true })
    const noOrg = await app.request('/api/auth/setup', { method: 'POST', headers: { 'content-type': 'application/json', origin: config.publicUrl }, body: JSON.stringify({ ...setupBody, organisation: '' }) })
    expect(noOrg.status).toBe(400)
    expect((await setup()).status).toBe(200)
    expect(await getSetting('organisation')).toMatchObject({ name: 'Praxis Müller', street: '', country: 'Deutschland' })
    expect(await (await app.request('/api/setup-status')).json()).toEqual({ benoetigtSetup: false })
    expect((await getSetting('branding')).instanceName).toBe('Praxis Müller') // ohne instanceName gilt die Organisation
    const again = await setup()
    expect(again.status).toBe(410)
    expect((await again.json()).error.code).toBe('gone')
  })
})
