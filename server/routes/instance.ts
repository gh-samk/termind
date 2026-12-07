import { and, count, eq, gte, inArray, max } from 'drizzle-orm'
import { Hono } from 'hono'
import { version } from '../../package.json'
import { config } from '../config'
import { db } from '../db/client'
import { bookings, sessions, users } from '../db/schema'
import { AppError } from '../lib/errors'
import { isSetupComplete, safeEqual } from '../services/auth'

/** Schnittstellen für die Verwaltung (SaaS-Instant), ohne Anmeldung bzw. mit METRICS_TOKEN. */
export const instanceRoutes = new Hono()
  .get('/setup-status', async (c) => {
    c.header('Cache-Control', 'no-store')
    return c.json({ benoetigtSetup: !(await isSetupComplete()) })
  })
  .get('/metrics', async (c) => {
    c.header('Cache-Control', 'no-store')
    if (config.metricsToken.length < 32) throw new AppError('not_found', 'Unbekannter Endpunkt.')
    const auth = c.req.header('authorization')
    const bearer = auth?.toLowerCase().startsWith('bearer ') ? auth.slice(7).trim() : ''
    if (!safeEqual(bearer, config.metricsToken)) throw new AppError('unauthorized', 'Kein Zugriff.')
    const day = (iso: string | null) => iso?.slice(0, 10) ?? null
    let m = { datenbank: 'gestoert', aktivePersonen: null as number | null, letzteAnmeldungAm: null as string | null, bookings30d: null as number | null, lastEntryAt: null as string | null }
    try {
      const since = new Date(Date.now() - 30 * 86_400_000).toISOString()
      // Sitzungen leben 30 Tage: ohne Anmeldung in dieser Zeit bleibt letzteAnmeldungAm leer
      const [[u], [s], [b], [last]] = await Promise.all([
        db.select({ n: count() }).from(users),
        db.select({ at: max(sessions.createdAt) }).from(sessions).where(eq(sessions.pendingSecondFactor, false)),
        db.select({ n: count() }).from(bookings).where(and(gte(bookings.createdAt, since), inArray(bookings.status, ['confirmed', 'pending']))),
        db.select({ at: max(bookings.createdAt) }).from(bookings),
      ])
      m = { datenbank: 'erreichbar', aktivePersonen: u.n, letzteAnmeldungAm: day(s.at), bookings30d: b.n, lastEntryAt: day(last.at) }
    } catch (e) {
      console.error('[termind] Kennzahlen: Datenbankabfrage fehlgeschlagen', e)
    }
    return c.json({
      datenbank: m.datenbank,
      aktivePersonen: m.aktivePersonen,
      letzteAnmeldungAm: m.letzteAnmeldungAm,
      appVersion: version,
      organisationsnameStimmt: null,
      werte: { bookings_30d: m.bookings30d, last_entry_at: m.lastEntryAt },
    })
  })
