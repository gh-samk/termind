import { beforeEach, describe, expect, it, vi } from 'vitest'
import { settings } from '../db/schema'
import { decrypt } from '../lib/util'
import { db, initDbForTests } from '../test/db'
import { getSetting, MANAGED_SMTP, seedSmtpFromEnv, setSetting, updateSmtp } from './settings'

await initDbForTests()

const KEYS = ['SMTP_HOST', 'SMTP_PORT', 'SMTP_USER', 'SMTP_PASS', 'SMTP_FROM']
beforeEach(async () => {
  for (const k of KEYS) delete process.env[k]
  await db.delete(settings)
})
const env = (v: Record<string, string>) => Object.assign(process.env, v)
const owner = { type: 'user' as const, userId: 'u', role: 'owner' as const }
const form = { host: 'smtp.example.de', port: 587, security: 'starttls' as const, user: 'u', fromName: 'Praxis', fromEmail: 'hallo@example.de', replyTo: '' }

describe('seedSmtpFromEnv', () => {
  it('legt an: Port 587 = starttls, Name <Adresse>, Passwort verschlüsselt, managed, lastSmtpOk leer', async () => {
    env({ SMTP_HOST: 'smtp.example.de', SMTP_USER: 'u', SMTP_PASS: 'geheim', SMTP_FROM: 'Praxis Muster <hallo@example.de>' })
    await seedSmtpFromEnv()
    const s = (await getSetting('smtp'))!
    expect(s).toMatchObject({ host: 'smtp.example.de', port: 587, security: 'starttls', user: 'u', fromName: 'Praxis Muster', fromEmail: 'hallo@example.de', replyTo: '', managed: true })
    expect(decrypt(s.passwordEnc!)).toBe('geheim')
    expect(await getSetting('lastSmtpOk')).toBe('')
  })

  it('reine Adresse: Name = Instanzname; Port 465 = tls; leeres SMTP_PASS = kein passwordEnc', async () => {
    env({ SMTP_HOST: 'smtp.example.de', SMTP_PORT: '465', SMTP_PASS: '', SMTP_FROM: 'hallo@example.de' })
    await seedSmtpFromEnv()
    expect(await getSetting('smtp')).toMatchObject({ port: 465, security: 'tls', fromName: 'termind', fromEmail: 'hallo@example.de', passwordEnc: null })
  })

  it('leerer Port = 587, ungültiger Port legt nichts an und warnt', async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {})
    env({ SMTP_HOST: 'smtp.example.de', SMTP_PORT: '', SMTP_FROM: 'hallo@example.de' })
    await seedSmtpFromEnv()
    expect((await getSetting('smtp'))!.port).toBe(587)
    await db.delete(settings)
    process.env.SMTP_PORT = 'abc'
    await seedSmtpFromEnv()
    expect(await getSetting('smtp')).toBeNull()
    expect(warn).toHaveBeenCalledTimes(1)
    warn.mockRestore()
  })

  it.each(['0', '65536', '587.5'])('ungültiger Port %s: nichts angelegt, Warnung', async (port) => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {})
    env({ SMTP_HOST: 'smtp.example.de', SMTP_PORT: port, SMTP_FROM: 'hallo@example.de' })
    await seedSmtpFromEnv()
    expect(await getSetting('smtp')).toBeNull()
    expect(warn).toHaveBeenCalledTimes(1)
    warn.mockRestore()
  })

  it('Port 65535 ist gültig', async () => {
    env({ SMTP_HOST: 'smtp.example.de', SMTP_PORT: '65535', SMTP_FROM: 'hallo@example.de' })
    await seedSmtpFromEnv()
    expect((await getSetting('smtp'))!.port).toBe(65535)
  })

  it('ungültiges oder leeres SMTP_FROM: nichts anlegen, jedes Mal eine Warnung', async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {})
    env({ SMTP_HOST: 'smtp.example.de', SMTP_FROM: 'kein-mail' })
    await seedSmtpFromEnv()
    process.env.SMTP_FROM = ''
    await seedSmtpFromEnv()
    expect(await getSetting('smtp')).toBeNull()
    expect(warn).toHaveBeenCalledTimes(2)
    warn.mockRestore()
  })

  it('managed: rotiertes Passwort wird übernommen und lastSmtpOk geleert; unverändert bleibt alles', async () => {
    env({ SMTP_HOST: 'smtp.example.de', SMTP_USER: 'u', SMTP_PASS: 'alt', SMTP_FROM: 'hallo@example.de' })
    await seedSmtpFromEnv()
    await setSetting('lastSmtpOk', '2026-01-01T00:00:00.000Z')
    const before = (await getSetting('smtp'))!
    await seedSmtpFromEnv()
    expect(await getSetting('smtp')).toEqual(before) // gleiche Werte: nicht neu geschrieben (anderer IV wäre sichtbar)
    expect(await getSetting('lastSmtpOk')).toBe('2026-01-01T00:00:00.000Z')
    process.env.SMTP_PASS = 'neu'
    await seedSmtpFromEnv()
    expect(decrypt((await getSetting('smtp'))!.passwordEnc!)).toBe('neu')
    expect(await getSetting('lastSmtpOk')).toBe('')
  })

  it('unmanaged (Inhaber hat selbst gespeichert) und ohne SMTP_HOST: nichts ändert sich', async () => {
    const own = { host: 'eigen.example.de', port: 25, security: 'none' as const, user: '', passwordEnc: null, fromName: 'E', fromEmail: 'e@example.de', replyTo: '' }
    await setSetting('smtp', own)
    await setSetting('lastSmtpOk', 'ok')
    env({ SMTP_HOST: 'smtp.example.de', SMTP_PASS: 'x', SMTP_FROM: 'hallo@example.de' })
    await seedSmtpFromEnv()
    expect(await getSetting('smtp')).toEqual(own)
    expect(await getSetting('lastSmtpOk')).toBe('ok')
    await setSetting('smtp', { ...own, managed: true })
    delete process.env.SMTP_HOST
    await seedSmtpFromEnv()
    expect(await getSetting('smtp')).toEqual({ ...own, managed: true })
  })
})

describe('updateSmtp bei bereitgestelltem Postausgang', () => {
  const seed = async () => {
    env({ SMTP_HOST: 'smtp.example.de', SMTP_USER: 'u', SMTP_PASS: 'pw', SMTP_FROM: 'hallo@example.de' })
    await seedSmtpFromEnv()
  }

  it('lehnt andere Absenderadresse oder anderen Server ohne Passwort ab', async () => {
    await seed()
    await expect(updateSmtp(owner, { ...form, fromEmail: 'anders@example.de' })).rejects.toThrow(MANAGED_SMTP)
    await expect(updateSmtp(owner, { ...form, host: 'smtp.anders.de' })).rejects.toThrow(MANAGED_SMTP)
    expect((await getSetting('smtp'))!.fromEmail).toBe('hallo@example.de')
  })

  it('erlaubt fromName und replyTo, bleibt managed', async () => {
    await seed()
    await updateSmtp(owner, { ...form, fromName: 'Neu', replyTo: 'antwort@example.de' })
    expect(await getSetting('smtp')).toMatchObject({ fromName: 'Neu', replyTo: 'antwort@example.de', managed: true })
  })

  it('mit eigenem Passwort: managed=false, der Start fasst nichts mehr an', async () => {
    await seed()
    await updateSmtp(owner, { ...form, host: 'smtp.eigen.de', fromEmail: 'mein@example.de', password: 'eigenes' })
    expect((await getSetting('smtp'))!.managed).toBe(false)
    process.env.SMTP_PASS = 'rotiert'
    await seedSmtpFromEnv()
    expect(await getSetting('smtp')).toMatchObject({ host: 'smtp.eigen.de', fromEmail: 'mein@example.de' })
  })

  it('managed im Body wird ignoriert: unmanaged bleibt false, managed nur über den Seed', async () => {
    await updateSmtp(owner, { ...form, password: 'pw', managed: true } as typeof form & { password: string })
    expect((await getSetting('smtp'))!.managed).toBe(false)
    await setSetting('smtp', { ...(await getSetting('smtp'))!, managed: true })
    await updateSmtp(owner, { ...form, password: 'pw2' })
    expect((await getSetting('smtp'))!.managed).toBe(false)
  })
})
