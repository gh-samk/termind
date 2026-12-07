import { beforeAll, describe, expect, it } from 'vitest'
import { createApp } from '../app'
import { config } from '../config'
import { db, initDbForTests } from '../test/db'
import { makeUser } from '../test/helpers'
import { users } from '../db/schema'
import { eq } from 'drizzle-orm'

beforeAll(initDbForTests)

const app = createApp()
let n = 0
const body = { name: 'Praxis Müller', street: 'Hauptstr.', houseNumber: '', postalCode: '10115', city: 'Berlin', country: 'Deutschland', billingEmail: 'rechnung@example.de', vatId: '' }

async function login(email: string) {
  const r = await app.request('/api/auth/login', { method: 'POST', headers: { 'content-type': 'application/json', origin: config.publicUrl, 'x-forwarded-for': `192.0.2.${++n}` }, body: JSON.stringify({ email, password: 'altes-passwort-123' }) })
  return r.headers.get('set-cookie')!.split(';')[0]
}
const put = (cookie: string, origin = config.publicUrl) => app.request('/api/settings/organisation', { method: 'PUT', headers: { 'content-type': 'application/json', origin, cookie }, body: JSON.stringify(body) })

describe('PUT /api/settings/organisation', () => {
  it('Inhaber 200, Mitglied 403, fremde Herkunft 403; GET /api/settings enthält organisation', async () => {
    await makeUser('inhaber@example.de')
    const member = await makeUser('mitglied@example.de')
    await db.update(users).set({ role: 'member' }).where(eq(users.id, member))
    const owner = await login('inhaber@example.de')
    const mem = await login('mitglied@example.de')
    expect((await put(mem)).status).toBe(403)
    expect((await put(owner, 'https://evil.example')).status).toBe(403)
    const ok = await put(owner)
    expect(ok.status).toBe(200)
    expect(await ok.json()).toMatchObject({ name: 'Praxis Müller', billingEmail: 'rechnung@example.de' })
    const s = await (await app.request('/api/settings', { headers: { cookie: owner } })).json()
    expect(s.organisation).toMatchObject({ name: 'Praxis Müller', city: 'Berlin' })
  })
})
