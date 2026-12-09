/** @vitest-environment node */
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';

const SRC_ROOT = path.resolve(__dirname, '../..');
const APP_TSX = readFileSync(path.join(SRC_ROOT, 'App.tsx'), 'utf8');

const WRAPPER_COMPONENTS = new Set([
  'Route', 'ProtectedRoute', 'Layout', 'StaffOnlyRoute', 'ClientOnlyRoute', 'CapabilityRoute',
  'LegacyCompanyRedirect', 'CompanyScopedRoute', 'AuditHistoryRoute', 'HistoricalPayrollRoute',
  'PayrollFilesRoute', 'AdminOnlyRoute', 'SuperAdminOnlyRoute', 'OrganizationAdminRoute',
  'FinanceBookGate', 'Navigate', 'W4ExemptRenewalsRoute',
]);

// Components that only redirect or delegate rendering to another padded workspace component.
const DELEGATE_ONLY = new Set(['Form500Page', 'PayRunWorkspace']);

const PAD_RE = /\b(?:p-[1-9]|px-[1-9]|pl-[1-9]|p-\[|px-\[|pageClass\()/;

function resolveRouteFiles(): Array<{ name: string; filePath: string; relPath: string }> {
  const imports = new Map<string, string>();
  for (const m of APP_TSX.matchAll(/import\s+(?:(\w+)|\{\s*([^}]+)\s*\})\s+from\s+['"](@\/[^'"]+)['"]/g)) {
    const target = m[3].replace('@/', '');
    if (m[1]) {
      imports.set(m[1], target);
    } else if (m[2]) {
      for (const part of m[2].split(',')) {
        const name = part.trim().split(' as ').pop()?.trim();
        if (name) imports.set(name, target);
      }
    }
  }
  for (const m of APP_TSX.matchAll(/const\s+(\w+)\s*=\s*lazy\(\(\)\s*=>\s*import\(['"](@\/[^'"]+)['"]\)/g)) {
    imports.set(m[1], m[2].replace('@/', ''));
  }

  const start = APP_TSX.indexOf('<Layout />');
  const end = APP_TSX.indexOf('Catch-all redirect', start);
  const layoutBlock = APP_TSX.slice(start, end);
  const names = [...new Set([...layoutBlock.matchAll(/<([A-Z]\w+)\b/g)].map((m) => m[1]))]
    .filter((name) => !WRAPPER_COMPONENTS.has(name) && !DELEGATE_ONLY.has(name))
    .sort();

  const resolved: Array<{ name: string; filePath: string; relPath: string }> = [];
  for (const name of names) {
    const rel = imports.get(name);
    if (!rel) continue;
    const direct = path.join(SRC_ROOT, `${rel}.tsx`);
    const indexed = path.join(SRC_ROOT, rel, 'index.tsx');
    const filePath = existsSync(direct) ? direct : existsSync(indexed) ? indexed : null;
    if (filePath) {
      resolved.push({ name, filePath, relPath: path.relative(SRC_ROOT, filePath) });
    }
  }
  return resolved;
}

describe('Layout staff page mobile side gutter guard', () => {
  it('ensures every routed component inside Layout provides horizontal page gutter', () => {
    const routes = resolveRouteFiles();
    expect(routes.length).toBeGreaterThan(60);

    const missing: string[] = [];
    for (const { name, filePath, relPath } of routes) {
      const source = readFileSync(filePath, 'utf8');
      const exportMatch = source.match(
        new RegExp(`export\\s+(?:default\\s+)?(?:function\\s+${name}\\b|const\\s+${name}\\b|default\\s+function\\b)`),
      );
      const body = exportMatch?.index !== undefined ? source.slice(exportMatch.index) : source;
      const usesShell = body.includes('<Header') || body.includes('<FinancePageShell') || body.includes('<PageShell');

      if (!usesShell) {
        const returns = [...body.matchAll(/\n {2}return\s*\(\s*\n?\s*(?:<>\s*\n?\s*)?(<[A-Za-z][^>]{0,250}>)/g)].map((m) => m[1]);
        const bad = returns.filter((tag) => !tag.startsWith('<PageContainer') && !/^<[A-Z]/.test(tag) && !PAD_RE.test(tag));
        if (bad.length > 0) {
          missing.push(`${name} (${relPath}): unpadded root ${bad[0].replace(/\s+/g, ' ').slice(0, 80)}`);
        }
      } else {
        for (const m of body.matchAll(/<Header\b(?:=>|[^>])*\/>\s*(<[A-Za-z](?:=>|[^>]){0,240}>)/gs)) {
          const sibling = m[1];
          const prefix = body.slice(Math.max(0, (m.index ?? 0) - 300), m.index ?? 0);
          const parentPadded = PAD_RE.test(prefix) || prefix.includes('<PageContainer');
          const siblingPadded = sibling.startsWith('<PageContainer') || PAD_RE.test(sibling);
          if (!parentPadded && !siblingPadded) {
            missing.push(`${name} (${relPath}): unpadded content after <Header> -> ${sibling.replace(/\s+/g, ' ').slice(0, 80)}`);
          }
        }
      }
    }

    expect(missing).toEqual([]);
  });

  it('ensures raw HTML <table> elements in staff pages are wrapped in a horizontal scroll container', () => {
    const routes = resolveRouteFiles();
    const unwrapped: string[] = [];

    for (const { name, filePath, relPath } of routes) {
      const source = readFileSync(filePath, 'utf8');
      for (const m of source.matchAll(/<table\b/g)) {
        const idx = m.index ?? 0;
        const before = source.slice(Math.max(0, idx - 1200), idx);
        if (!/overflow-x-auto|overflow-auto|overflow-x-scroll/.test(before)) {
          const line = source.slice(0, idx).split('\n').length;
          unwrapped.push(`${name} (${relPath}:${line})`);
        }
      }
    }

    expect(unwrapped).toEqual([]);
  });
});
