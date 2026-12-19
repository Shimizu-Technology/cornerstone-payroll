/** @vitest-environment node */
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';

const SRC_ROOT = path.resolve(__dirname, '../..');
const APP_TSX = readFileSync(path.join(SRC_ROOT, 'App.tsx'), 'utf8');

const WRAPPER_COMPONENTS = new Set([
  'Route', 'ProtectedRoute', 'Layout', 'StaffOnlyRoute', 'ClientOnlyRoute', 'CapabilityRoute',
  'LegacyCompanyRedirect', 'CompanyScopedRoute', 'CompanyTimeRoute', 'AuditHistoryRoute', 'HistoricalPayrollRoute',
  'PayrollFilesRoute', 'AdminOnlyRoute', 'SuperAdminOnlyRoute', 'OrganizationAdminRoute',
  'FinanceBookGate', 'Navigate', 'W4ExemptRenewalsRoute', 'FormReviewRoute',
]);

// Components that only redirect or delegate rendering to another padded workspace component.
const DELEGATE_ONLY = new Set(['Form500Page', 'PayRunWorkspace']);

// Minimum 16px mobile horizontal gutter (Tailwind scale 4+ or explicit >= 16px / >= 1rem).
const PAD_RE = /\b(?:p-(?:[4-9]|1[0-2])|px-(?:[4-9]|1[0-2])|pl-(?:[4-9]|1[0-2])|p-\[(?:1[6-9]|[2-9]\d)px\]|px-\[(?:1[6-9]|[2-9]\d)px\]|p-\[(?:[1-9](?:\.\d+)?rem)\]|px-\[(?:[1-9](?:\.\d+)?rem)\]|pageClass\()/;

function resolveRouteFiles(): {
  resolved: Array<{ name: string; filePath: string; relPath: string }>;
  unresolved: string[];
  routeCount: number;
} {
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
  for (const m of APP_TSX.matchAll(/const\s+(\w+)\s*=\s*lazy(?:Page)?\(\(\)\s*=>\s*import\(['"](@\/[^'"]+)['"]\)/g)) {
    imports.set(m[1], m[2].replace('@/', ''));
  }

  const start = APP_TSX.indexOf('<Layout />');
  const end = APP_TSX.indexOf('Catch-all redirect', start);
  const layoutBlock = APP_TSX.slice(start, end);
  const routeCount = [...layoutBlock.matchAll(/<Route\b/g)].length;
  const names = [...new Set([...layoutBlock.matchAll(/(?:<|\bpage=\{)([A-Z]\w+)\b/g)].map((m) => m[1]))]
    .filter((name) => !WRAPPER_COMPONENTS.has(name) && !DELEGATE_ONLY.has(name))
    .sort();

  const resolved: Array<{ name: string; filePath: string; relPath: string }> = [];
  const unresolved: string[] = [];
  for (const name of names) {
    const rel = imports.get(name);
    if (!rel) {
      unresolved.push(name);
      continue;
    }
    const direct = path.join(SRC_ROOT, `${rel}.tsx`);
    const indexed = path.join(SRC_ROOT, rel, 'index.tsx');
    const filePath = existsSync(direct) ? direct : existsSync(indexed) ? indexed : null;
    if (filePath) {
      resolved.push({ name, filePath, relPath: path.relative(SRC_ROOT, filePath) });
    } else {
      unresolved.push(`${name} -> ${rel}`);
    }
  }
  return { resolved, unresolved, routeCount };
}

describe('Layout staff page mobile side gutter guard', () => {
  it('ensures PageContainer itself provides at least 16px mobile horizontal gutter', () => {
    const containerSource = readFileSync(path.join(SRC_ROOT, 'components/layout/PageContainer.tsx'), 'utf8');
    expect(PAD_RE.test(containerSource)).toBe(true);
  });

  it('ensures every routed component inside Layout resolves and provides at least 16px horizontal page gutter', () => {
    const { resolved: routes, unresolved, routeCount } = resolveRouteFiles();
    expect(unresolved).toEqual([]);
    expect(routeCount).toBeGreaterThanOrEqual(90);
    expect(routes.length).toBeGreaterThanOrEqual(70);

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
    const { resolved: routes } = resolveRouteFiles();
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
