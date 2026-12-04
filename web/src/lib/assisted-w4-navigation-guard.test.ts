// @vitest-environment jsdom
import { readdirSync, readFileSync, statSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { isAssistedW4Path } from './analytics';
import { resolveAssistedW4Href } from './assisted-w4-navigation-guard';

const srcDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const SOURCE_EXT_PATTERN = /\.(?:[cm]?[jt]sx?)$/;
const TEST_FILE_PATTERN = /\.(?:test|spec)\.[cm]?[jt]sx?$/;

function collectProductionSourceFiles(dir: string): string[] {
  const results: string[] = [];
  for (const entry of readdirSync(dir)) {
    const fullPath = path.join(dir, entry);
    const stat = statSync(fullPath);
    if (stat.isDirectory()) {
      results.push(...collectProductionSourceFiles(fullPath));
    } else if (SOURCE_EXT_PATTERN.test(entry) && !TEST_FILE_PATTERN.test(entry)) {
      results.push(fullPath);
    }
  }
  return results;
}

function stripComments(source: string): string {
  // Strip block comments and line comments outside string/template literals.
  return source.replace(
    /\/\*[\s\S]*?\*\/|(^|[^:\\])\/\/[^\n]*|'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|`(?:\\.|[^`\\])*`/g,
    (match, prefix) => {
      if (match.startsWith('/*')) return ' ';
      if (match.startsWith("'") || match.startsWith('"') || match.startsWith('`')) return match;
      return `${prefix ?? ''} `;
    },
  );
}

const ASSISTED_W4_TARGET_PATTERN =
  /['"`]\/assisted-w4(?:[/?#"'`\s]|$)|\bassistedW4HandoffPath\b|\bASSISTED_W4_PATH\b/i;

/**
 * Finds forbidden in-app React Router navigations targeting `/assisted-w4`:
 * - `<Link ... to=...>`, `<NavLink ... to=...>`, `<Navigate ... to=...>`
 * - `navigate(...)` / `router.navigate(...)`
 *
 * Full-document transitions (`window.location.assign`, `window.location.replace`,
 * `assistedW4Navigation.assign/replace`) and `<Route path="/assisted-w4">` are allowed.
 */
function findForbiddenAssistedW4Navigations(source: string): string[] {
  const cleaned = stripComments(source);
  const violations: string[] = [];

  // 1. Scan JSX tags: <Link ...>, <NavLink ...>, <Navigate ...>
  const jsxTagPattern = /<(Link|NavLink|Navigate)\b/g;
  let tagMatch: RegExpExecArray | null;
  while ((tagMatch = jsxTagPattern.exec(cleaned)) !== null) {
    let i = tagMatch.index + tagMatch[0].length;
    let braceDepth = 0;
    let quote: '"' | "'" | '`' | null = null;
    while (i < cleaned.length) {
      const ch = cleaned[i];
      if (quote) {
        if (ch === '\\') {
          i += 2;
          continue;
        }
        if (ch === quote) quote = null;
      } else if (ch === '"' || ch === "'" || ch === '`') {
        quote = ch;
      } else if (ch === '{') {
        braceDepth += 1;
      } else if (ch === '}') {
        braceDepth = Math.max(0, braceDepth - 1);
      } else if (ch === '>' && braceDepth === 0) {
        break;
      }
      i += 1;
    }

    const fullTag = cleaned.slice(tagMatch.index, i + 1);
    if (/\bto\s*=/.test(fullTag) && ASSISTED_W4_TARGET_PATTERN.test(fullTag)) {
      violations.push(fullTag.replace(/\s+/g, ' ').trim());
    }
  }

  // 2. Scan function calls: navigate(...) and router.navigate(...)
  const navCallPattern = /(?:\brouter\s*\.\s*|\b)navigate\s*\(/g;
  let navMatch: RegExpExecArray | null;
  while ((navMatch = navCallPattern.exec(cleaned)) !== null) {
    // Ignore method definitions like `function navigate(`
    const before = cleaned.slice(Math.max(0, navMatch.index - 20), navMatch.index);
    if (/\bfunction\s+$/.test(before)) continue;

    let i = navMatch.index + navMatch[0].length;
    let parenDepth = 1;
    let quote: '"' | "'" | '`' | null = null;
    while (i < cleaned.length && parenDepth > 0) {
      const ch = cleaned[i];
      if (quote) {
        if (ch === '\\') {
          i += 2;
          continue;
        }
        if (ch === quote) quote = null;
      } else if (ch === '"' || ch === "'" || ch === '`') {
        quote = ch;
      } else if (ch === '(') {
        parenDepth += 1;
      } else if (ch === ')') {
        parenDepth -= 1;
      }
      i += 1;
    }

    const fullCall = cleaned.slice(navMatch.index, i);
    if (ASSISTED_W4_TARGET_PATTERN.test(fullCall)) {
      violations.push(fullCall.replace(/\s+/g, ' ').trim());
    }
  }

  return violations;
}

describe('assisted W-4 full-document navigation guard', () => {
  it('detects all forbidden in-app navigate() and <Link>/<NavLink>/<Navigate> patterns and ignores full-document transitions', () => {
    const forbiddenSamples = [
      `navigate('/assisted-w4')`,
      `navigate("/assisted-w4#handoff=abc", { replace: true })`,
      'navigate(`/assisted-w4?step=${step}`)',
      `navigate({ pathname: '/assisted-w4', hash: '#handoff=1' })`,
      `navigate(assistedW4HandoffPath(grant))`,
      `navigate(ASSISTED_W4_PATH)`,
      `router.navigate('/assisted-w4')`,
      `navigate('/ASSISTED-W4/')`,
      `<Link to="/assisted-w4">Open</Link>`,
      `<Link className="btn" to={'/assisted-w4/step'}>Open</Link>`,
      '<Link to={`/assisted-w4#handoff=${grant}`}>Open</Link>',
      `<Link to={{ pathname: '/assisted-w4' }}>Open</Link>`,
      `<Link to={assistedW4HandoffPath(grant)}>Open</Link>`,
      `<NavLink to="/assisted-w4">Open</NavLink>`,
      `<Navigate to="/assisted-w4" replace />`,
    ];

    for (const sample of forbiddenSamples) {
      expect(
        findForbiddenAssistedW4Navigations(sample),
        `expected scanner to reject: ${sample}`,
      ).toHaveLength(1);
    }

    const allowedSamples = [
      `assistedW4Navigation.replace('/assisted-w4#handoff=abc')`,
      `assistedW4Navigation.assign('/assisted-w4')`,
      `window.location.replace('/assisted-w4#handoff=abc')`,
      `window.location.assign('/assisted-w4')`,
      `<Route path="/assisted-w4" element={<AssistedW4SignPage />} />`,
      `<Link to="/app">Dashboard</Link>`,
      `navigate('/login')`,
      `// Never call navigate('/assisted-w4') or <Link to="/assisted-w4">`,
      `/* <Navigate to="/assisted-w4" /> */`,
    ];

    for (const sample of allowedSamples) {
      expect(
        findForbiddenAssistedW4Navigations(sample),
        `expected scanner to allow: ${sample}`,
      ).toEqual([]);
    }
  });

  it('contains zero in-app React Router links or navigate() calls to /assisted-w4 anywhere in web/src', () => {
    const files = collectProductionSourceFiles(srcDir);
    expect(files.length).toBeGreaterThan(50);

    const violations: Array<{ file: string; match: string }> = [];
    for (const file of files) {
      const source = readFileSync(file, 'utf8');
      for (const match of findForbiddenAssistedW4Navigations(source)) {
        violations.push({
          file: path.relative(srcDir, file),
          match,
        });
      }
    }

    expect(
      violations,
      'Use assistedW4Navigation.replace/assign (full-document navigation) instead of React Router links or navigate() for /assisted-w4.',
    ).toEqual([]);
  });

  it('resolves assisted W-4 targets across absolute, relative, case-variant, and object To values', () => {
    expect(isAssistedW4Path('/assisted-w4')).toBe(true);
    expect(isAssistedW4Path('/assisted-w4/')).toBe(true);
    expect(isAssistedW4Path('/assisted-w4/step')).toBe(true);
    expect(isAssistedW4Path('/Assisted-W4?foo=1#handoff=abc')).toBe(true);
    expect(isAssistedW4Path('//assisted-w4')).toBe(true);
    expect(isAssistedW4Path('/assisted-w4-other')).toBe(false);

    expect(resolveAssistedW4Href('/assisted-w4', '/app')).toBe('/assisted-w4');
    expect(resolveAssistedW4Href('/assisted-w4#handoff=abc', '/companies/42/employees/7')).toBe('/assisted-w4#handoff=abc');
    expect(resolveAssistedW4Href('/ASSISTED-W4/?x=1', '/app')).toBe('/ASSISTED-W4/?x=1');
    expect(resolveAssistedW4Href({ pathname: '/assisted-w4', search: '?a=1', hash: '#b' }, '/app')).toBe('/assisted-w4?a=1#b');
    expect(resolveAssistedW4Href('assisted-w4', '/companies/42', { routePathnameBase: '/' })).toBe('/assisted-w4');
    expect(resolveAssistedW4Href('../assisted-w4', '/app', { relative: 'path' })).toBe('/assisted-w4');
    expect(resolveAssistedW4Href('assisted-w4', '/companies/42', { relative: 'path' })).toBeNull();
    expect(resolveAssistedW4Href('?refresh=1', '/assisted-w4')).toBe('/assisted-w4?refresh=1');
    expect(resolveAssistedW4Href({ search: '?refresh=1' }, '/assisted-w4')).toBe('/assisted-w4?refresh=1');
    expect(resolveAssistedW4Href('/app', '/login')).toBeNull();
    expect(resolveAssistedW4Href('https://evil.example/assisted-w4', '/app')).toBeNull();
  });
});
