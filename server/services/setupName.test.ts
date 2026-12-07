import { beforeAll, expect, it } from 'vitest'
import { config } from '../config'
import { initDbForTests } from '../test/db'
import { runSetup } from './auth'
import { getSetting } from './settings'

beforeAll(initDbForTests)

it('Anzeigename aus langer Organisation wird nach Zeichen gekürzt, nicht mitten im Emoji', async () => {
  const organisation = 'a'.repeat(79) + '😀' + 'b'
  await runSetup({ organisation, name: 'Test Person', email: 'a@example.de', password: 'langes-passwort-1', timezone: 'Europe/Berlin' }, config.setupToken)
  const n = (await getSetting('branding')).instanceName
  expect(n).toBe('a'.repeat(79) + '😀')
  expect(n).not.toMatch(/[\ud800-\udbff](?![\udc00-\udfff])|(?<![\ud800-\udbff])[\udc00-\udfff]/)
})
