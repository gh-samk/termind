import { eq } from 'drizzle-orm'
import { beforeAll, describe, expect, it } from 'vitest'
import { organisationSchema } from '../../shared/schemas'
import { auditLog } from '../db/schema'
import type { Actor } from '../lib/actor'
import { db, initDbForTests } from '../test/db'
import { makeUser } from '../test/helpers'
import { getOnboarding } from './onboarding'
import { getSetting, updateOrganisation } from './settings'

beforeAll(initDbForTests)

const full = { name: 'Praxis Müller', street: 'Hauptstr.', houseNumber: '', postalCode: '10115', city: 'Berlin', country: 'Deutschland', billingEmail: 'rechnung@example.de', vatId: '' }

describe('organisationSchema', () => {
  it('Pflichtfelder fehlen: abgelehnt; Hausnummer und USt-IdNr. optional', () => {
    expect(organisationSchema.safeParse(full).success).toBe(true)
    const { houseNumber: _h, vatId: _v, ...noOptional } = full
    expect(organisationSchema.safeParse(noOptional).success).toBe(true)
    for (const k of ['name', 'street', 'postalCode', 'city', 'country', 'billingEmail'] as const) {
      expect(organisationSchema.safeParse({ ...full, [k]: '' }).success, k).toBe(false)
    }
    expect(organisationSchema.safeParse({ ...full, billingEmail: 'keine-mail' }).success).toBe(false)
    expect(organisationSchema.safeParse({ ...full, name: 'x'.repeat(121) }).success).toBe(false)
  })

  it('USt-IdNr.: Schreibweisen werden vereinheitlicht, DE braucht genau 9 Ziffern', () => {
    const vat = (vatId: string) => organisationSchema.safeParse({ ...full, vatId })
    expect(vat('unsinn!').success).toBe(false)
    expect(vat('DE12').success).toBe(false)
    expect(vat('DE1234567890').success).toBe(false)
    for (const v of [' de123456789 ', 'de 123 456 789', 'DE-123.456.789']) expect(vat(v).data?.vatId).toBe('DE123456789')
    expect(vat('ATU12345678').success).toBe(true)
    expect(vat('').data?.vatId).toBe('')
    expect(vat('DE\u2011123\u2010456\u2013789').data?.vatId).toBe('DE123456789') // Unicode-Bindestriche
    expect(vat('DE' + '1'.repeat(40)).success).toBe(false)
  })

  it('Name wird NFC-normalisiert, Rechnungs-E-Mail getrimmt und kleingeschrieben', () => {
    const o = organisationSchema.parse({ ...full, name: 'Mu\u0308ller', billingEmail: ' Rechnung@Example.DE ' })
    expect(o.name).toBe('Müller')
    expect(o.billingEmail).toBe('rechnung@example.de')
  })
})

describe('updateOrganisation und Erste Schritte', () => {
  it('nur der Inhaber darf ändern, mit Audit-Eintrag; der Schritt ist erst mit allen Pflichtfeldern erledigt', async () => {
    const a = { type: 'user', userId: await makeUser('org@example.de'), role: 'owner' } as Actor
    const step = async () => (await getOnboarding(a)).steps.find((s) => s.id === 'organisation')
    expect((await step())?.done).toBe(false)
    await expect(updateOrganisation({ type: 'user', userId: 'm', role: 'member' } as Actor, organisationSchema.parse(full))).rejects.toThrow()
    expect(await getSetting('organisation')).toMatchObject({ name: '' })
    const saved = await updateOrganisation(a, organisationSchema.parse(full))
    expect(saved.updatedAt).toMatch(/^\d{4}-\d{2}-\d{2}T/)
    expect((await step())?.done).toBe(true)
    expect((await db.query.auditLog.findMany({ where: eq(auditLog.action, 'Organisation & Rechnungsdaten geändert') })).length).toBe(1)
  })
})
