import { eq } from 'drizzle-orm'
import type { z } from 'zod'
import { type brandingSchema, type organisationSchema, smtpSchema } from '../../shared/schemas'
import type { Branding } from '../../shared/types'
import type { MailTexts } from '../mail/templates'
import { db } from '../db/client'
import { settings } from '../db/schema'
import { type Actor, requireOwner } from '../lib/actor'
import { AppError, invalid } from '../lib/errors'
import { decrypt, encrypt, nowIso } from '../lib/util'
import { resolveSmtpHost } from '../mail/transport'
import { audit } from './audit'

export interface SmtpSettings {
  host: string
  port: number
  security: 'starttls' | 'tls' | 'none'
  user: string
  passwordEnc: string | null
  fromName: string
  fromEmail: string
  replyTo: string
  /** Vom Betreiber (SMTP_*) bereitgestellt: Server und Absenderadresse nur mit eigenem Passwort änderbar */
  managed?: boolean
}

export interface Organisation {
  name: string
  street: string
  houseNumber: string
  postalCode: string
  city: string
  country: string
  billingEmail: string
  vatId: string
  /** ISO-Zeitpunkt der letzten Änderung, leer = nie gespeichert */
  updatedAt: string
}

interface SettingsMap {
  setupComplete: boolean
  organisation: Organisation
  branding: Branding
  smtp: SmtpSettings | null
  retentionMonths: number
  mailTexts: MailTexts
  /** Zeitpunkt der letzten erfolgreichen Testmail mit den gespeicherten Mail-Einstellungen („“ = noch keine) */
  lastSmtpOk: string
  /** Fortschritt der Checkliste „Erste Schritte“ */
  onboarding: { availabilitySavedAt: string | null; hidden: boolean; doneDismissed: boolean }
}

const defaults: SettingsMap = {
  setupComplete: false,
  organisation: { name: '', street: '', houseNumber: '', postalCode: '', city: '', country: 'Deutschland', billingEmail: '', vatId: '', updatedAt: '' },
  branding: { instanceName: 'termind', accentHue: 172, imprintUrl: '', privacyUrl: '', consentRequired: true },
  smtp: null,
  retentionMonths: 12,
  mailTexts: {},
  lastSmtpOk: '',
  onboarding: { availabilitySavedAt: null, hidden: false, doneDismissed: false },
}

export async function getSetting<K extends keyof SettingsMap>(key: K): Promise<SettingsMap[K]> {
  const row = await db.query.settings.findFirst({ where: eq(settings.key, key) })
  if (!row) return defaults[key]
  const v = row.value as SettingsMap[K]
  return typeof defaults[key] === 'object' && defaults[key] !== null && v ? { ...(defaults[key] as object), ...(v as object) } as SettingsMap[K] : v
}

export async function setSetting<K extends keyof SettingsMap>(key: K, value: SettingsMap[K]) {
  await db.insert(settings).values({ key, value }).onConflictDoUpdate({ target: settings.key, set: { value } })
}

export async function updateBranding(actor: Actor, input: z.infer<typeof brandingSchema>) {
  requireOwner(actor)
  const next = { ...(await getSetting('branding')), ...input }
  await setSetting('branding', next)
  await audit(actor, 'Marke & Rechtliches geändert', '', 'write')
  return next
}

/** Alle Pflichtfelder für die Rechnung gefüllt? (Hausnummer und USt-IdNr. sind optional.) */
export const isOrganisationComplete = (o: Organisation) => !!(o.name && o.street && o.postalCode && o.city && o.country && o.billingEmail)

export async function updateOrganisation(actor: Actor, input: z.infer<typeof organisationSchema>) {
  requireOwner(actor)
  const next: Organisation = { ...input, updatedAt: nowIso() }
  await setSetting('organisation', next)
  await audit(actor, 'Organisation & Rechnungsdaten geändert', next.name, 'write')
  return next
}

export const MANAGED_SMTP = 'Server, Port, Verschlüsselung, Benutzer und Absenderadresse des vom Betreiber bereitgestellten Postausgangs lassen sich nur mit einem eigenen Mailserver samt Passwort ändern.'
export const PASSWORD_AGAIN = 'Bitte gib das Passwort erneut ein, wenn du Server oder Benutzer änderst.'

/** Gleicher Server, Port, Verschlüsselung und Benutzer? Nur dann darf das gespeicherte Passwort weiterverwendet werden. */
export function sameConnection(a: { host: string; port: number; security: string; user: string }, b: { host: string; port: number; security: string; user: string }) {
  return a.host.trim().toLowerCase() === b.host.trim().toLowerCase() && Number(a.port) === Number(b.port) && a.security === b.security && a.user === b.user
}

/** SMTP speichern. Das Passwort wird verschlüsselt abgelegt und nie wieder ausgegeben. */
export async function updateSmtp(actor: Actor, input: z.infer<typeof smtpSchema>) {
  requireOwner(actor)
  const prev = await getSetting('smtp')
  if (prev?.managed && !input.password && (!sameConnection(prev, input) || prev.fromEmail !== input.fromEmail)) throw invalid(MANAGED_SMTP)
  if (!input.password && prev?.passwordEnc && !sameConnection(prev, input)) throw invalid(PASSWORD_AGAIN)
  // Interne Adressen werden nicht gespeichert (ein nicht auflösbarer Name schon: der Fehler zeigt sich beim Test)
  await resolveSmtpHost(input.host).catch((e) => { if (e instanceof AppError) throw e })
  const next: SmtpSettings = {
    host: input.host,
    port: input.port,
    security: input.security,
    user: input.user,
    passwordEnc: input.password ? encrypt(input.password) : (prev?.passwordEnc ?? null),
    fromName: input.fromName,
    fromEmail: input.fromEmail,
    replyTo: input.replyTo,
    managed: !!prev?.managed && !input.password,
  }
  await setSetting('smtp', next)
  // Neue Zugangsdaten: die letzte erfolgreiche Testmail gilt nicht mehr
  const changed = !prev || prev.host !== next.host || prev.port !== next.port || prev.security !== next.security || prev.user !== next.user || prev.fromEmail !== next.fromEmail || !!input.password
  if (changed) await setSetting('lastSmtpOk', '')
  await audit(actor, 'E-Mail-Versand (SMTP) geändert', input.host, 'write')
  return publicSmtp(next)
}

export function publicSmtp(s: SmtpSettings | null) {
  if (!s) return null
  const { passwordEnc, ...rest } = s
  return { ...rest, hasPassword: !!passwordEnc }
}

/** Zeigt der Name vor `<adresse>` oder nur eine Adresse? Gibt null zurück, wenn keine Adresse erkennbar ist. */
function parseFrom(raw: string) {
  const m = raw.trim().match(/^(?:"?([^"<]*?)"?\s*)?<([^<>\s]+)>$/) ?? raw.trim().match(/^()(\S+)$/)
  return m ? { name: (m[1] ?? '').trim(), email: m[2] } : null
}

/**
 * Start: Postausgang aus SMTP_* anlegen, wenn im Admin noch nichts gespeichert ist, und bei einem von
 * vom Betreiber bereitgestellten (managed) Eintrag nachziehen, damit rotierte Zugangsdaten ankommen.
 * Ein vom Inhaber selbst gespeicherter Eintrag bleibt unberührt. `lastSmtpOk` wird nie gesetzt.
 */
export async function seedSmtpFromEnv() {
  const e = process.env
  const host = e.SMTP_HOST?.trim()
  const prev = await getSetting('smtp')
  if (!host || (prev && !prev.managed)) return
  const from = parseFrom(e.SMTP_FROM ?? '')
  const port = Number(e.SMTP_PORT?.trim() || 587)
  const parsed = smtpSchema.safeParse({
    host,
    port,
    security: port === 465 ? 'tls' : 'starttls',
    user: e.SMTP_USER ?? '',
    fromName: prev?.fromName || from?.name || (await getSetting('branding')).instanceName || 'termind',
    fromEmail: from?.email ?? '',
    replyTo: prev?.replyTo ?? '',
  })
  if (!parsed.success) return void console.warn('[termind] Warnung: SMTP_* ist unvollständig oder ungültig (SMTP_FROM, SMTP_PORT), die Mail-Einstellungen wurden nicht vorbelegt.')
  const { password: _p, ...s } = parsed.data
  const next: SmtpSettings = { ...s, passwordEnc: e.SMTP_PASS ? encrypt(e.SMTP_PASS) : null, managed: true }
  if (prev) {
    const oldPass = prev.passwordEnc ? (() => { try { return decrypt(prev.passwordEnc) } catch { return null } })() : ''
    if (sameConnection(prev, next) && prev.fromEmail === next.fromEmail && oldPass === (e.SMTP_PASS ?? '')) return
    await setSetting('lastSmtpOk', '')
  }
  await setSetting('smtp', next)
}
