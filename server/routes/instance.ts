import { and, count, eq, gte, inArray, max } from 'drizzle-orm'
import { createHash } from 'node:crypto'
import { Hono } from 'hono'
import type { Context } from 'hono'
import { version } from '../../package.json'
import { config } from '../config'
import { db } from '../db/client'
import { bookings, sessions, users } from '../db/schema'
import { companyNameFingerprint, normalizeCompanyName } from '../../shared/companyName'
import { AppError } from '../lib/errors'
import { isSetupComplete, safeEqual } from '../services/auth'
import { getSetting, isOrganisationComplete } from '../services/settings'

/** Gemeinsame Prüfung der Lese-Endpunkte: ohne gültiges METRICS_TOKEN (ab 32 Zeichen) 404, bei falschem Bearer 401. */
function requireMetricsToken(c: Context) {
  c.header('Cache-Control', 'no-store')
  if (config.metricsToken.length < 32) throw new AppError('not_found', 'Unbekannter Endpunkt.')
  const auth = c.req.header('authorization')
  const bearer = auth?.toLowerCase().startsWith('bearer ') ? auth.slice(7).trim() : ''
  if (!safeEqual(bearer, config.metricsToken)) throw new AppError('unauthorized', 'Kein Zugriff.')
}

/** Schnittstellen für die Verwaltung (SaaS-Instant), ohne Anmeldung bzw. mit METRICS_TOKEN. */
export const instanceRoutes = new Hono()
  .get('/setup-status', async (c) => {
    c.header('Cache-Control', 'no-store')
    return c.json({ benoetigtSetup: !(await isSetupComplete()) })
  })
  .get('/metrics', async (c) => {
    requireMetricsToken(c)
    const day = (iso: string | null) => iso?.slice(0, 10) ?? null
    let m = { datenbank: 'gestoert', aktivePersonen: null as number | null, letzteAnmeldungAm: null as string | null, bookings30d: null as number | null, lastEntryAt: null as string | null, nameOk: null as boolean | null }
    try {
      const since = new Date(Date.now() - 30 * 86_400_000).toISOString()
      // Sitzungen leben 30 Tage: ohne Anmeldung in dieser Zeit bleibt letzteAnmeldungAm leer
      const [[u], [s], [b], [last]] = await Promise.all([
        db.select({ n: count() }).from(users),
        db.select({ at: max(sessions.createdAt) }).from(sessions).where(eq(sessions.pendingSecondFactor, false)),
        db.select({ n: count() }).from(bookings).where(and(gte(bookings.createdAt, since), inArray(bookings.status, ['confirmed', 'pending']))),
        db.select({ at: max(bookings.createdAt) }).from(bookings),
      ])
      // Der Name selbst geht nie über die Leitung, nur der Abgleich mit dem Abdruck der Verwaltung
      const want = c.req.query('nameAbdruck')?.toLowerCase()
      const name = (await getSetting('organisation')).name
      // Bleibt vom Namen nach der Normalisierung nichts übrig (z. B. nur CJK), ist ein Abgleich sinnlos: null
      const nameOk = normalizeCompanyName(name) && want && /^[0-9a-f]{64}$/.test(want) ? companyNameFingerprint(name.normalize('NFC'), (v) => createHash('sha256').update(v, 'utf8').digest('hex')) === want : null
      m = { nameOk, datenbank: 'erreichbar', aktivePersonen: u.n, letzteAnmeldungAm: day(s.at), bookings30d: b.n, lastEntryAt: day(last.at) }
    } catch (e) {
      console.error('[termind] Kennzahlen: Datenbankabfrage fehlgeschlagen', e)
    }
    return c.json({
      datenbank: m.datenbank,
      aktivePersonen: m.aktivePersonen,
      letzteAnmeldungAm: m.letzteAnmeldungAm,
      appVersion: version,
      organisationsnameStimmt: m.nameOk,
      werte: { bookings_30d: m.bookings30d, last_entry_at: m.lastEntryAt },
    })
  })
  .get('/organisation', async (c) => {
    requireMetricsToken(c)
    const o = await getSetting('organisation')
    // Ohne Namen gilt nichts als gespeichert (auch nicht die Vorgabe „Deutschland“)
    const v = (x: string) => (o.name && x ? x : null)
    return c.json({
      name: v(o.name),
      strasse: v(o.street),
      hausnummer: v(o.houseNumber),
      postleitzahl: v(o.postalCode),
      ort: v(o.city),
      land: v(o.country),
      rechnungsEmail: v(o.billingEmail),
      ustIdNr: v(o.vatId),
      vollstaendig: isOrganisationComplete(o),
      geaendertAm: v(o.updatedAt),
    })
  })
