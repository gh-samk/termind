/**
 * Logik unverändert übernommen aus saas-instant: packages/shared/src/company-name.ts (normalizeCompanyName, companyNameFingerprint); Testvektoren abgeglichen.
 * Die Normalisierung muss auf beiden Seiten gleich sein, sonst meldet der Namensabgleich in /api/metrics für
 * jede Instanz eine Abweichung. Bei Änderungen dort hier nachziehen; die Testfälle stehen in companyName.test.ts.
 * Der Abdruck ist SHA-256-hex(normalizeCompanyName(name)); die Hash-Funktion reicht der Aufrufer herein.
 */
export function normalizeCompanyName(name: string): string {
  const umlauts: Record<string, string> = {
    ä: 'ae',
    ö: 'oe',
    ü: 'ue',
    ß: 'ss',
  }
  let replaced = ''
  for (const chars of name.toLowerCase()) {
    replaced += umlauts[chars] ?? chars
  }
  return replaced
    .normalize('NFD')
    .replace(/[̀-ͯ]/g, '')
    .replace(/[^a-z0-9]+/g, '')
}

export function companyNameFingerprint(name: string, hash: (value: string) => string): string {
  return hash(normalizeCompanyName(name))
}
