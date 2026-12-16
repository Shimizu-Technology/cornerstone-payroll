import path from 'node:path';
import { fileURLToPath } from 'node:url';
import ts from 'typescript';
import { SOURCE_PROGRAM_TIMEOUT_MS } from '../test-support/timeouts';
import { describe, expect, it } from 'vitest';
import { isAssistedW4Path } from './analytics';

const srcDir = fileURLToPath(new URL('../', import.meta.url));
const supportedLinks = new Set(['Link', 'NavLink', 'Navigate']);
const handoffFile = 'components/employees/AssistedW4Section.tsx';

function importedNames(file: ts.SourceFile): Map<string, string> {
  const aliases = new Map<string, string>();
  for (const statement of file.statements) {
    if (!ts.isImportDeclaration(statement)) continue;
    const bindings = statement.importClause?.namedBindings;
    if (!bindings || !ts.isNamedImports(bindings)) continue;
    for (const { name, propertyName } of bindings.elements) {
      if (propertyName) aliases.set(name.text, propertyName.text);
    }
  }
  return aliases;
}

function constInitializer(node: ts.Identifier, checker: ts.TypeChecker): ts.Expression | undefined {
  const declaration = checker.getSymbolAtLocation(node)?.valueDeclaration;
  if (declaration && ts.isVariableDeclaration(declaration) && ts.isVariableDeclarationList(declaration.parent)
    && (declaration.parent.flags & ts.NodeFlags.Const)) {
    return declaration.initializer;
  }
  return undefined;
}

function callName(node: ts.Node, aliases: Map<string, string>): string | undefined {
  if (ts.isIdentifier(node)) return aliases.get(node.text) ?? node.text;
  if (ts.isPropertyAccessExpression(node)) return node.name.text;
  return undefined;
}

function isHandoffPathCall(node: ts.Expression, aliases: Map<string, string>): boolean {
  return ts.isCallExpression(node) && callName(node.expression, aliases) === 'assistedW4HandoffPath';
}

// Statically known pathname candidates. Unknown interpolations can be empty
// (for example an optional query or fragment); runtime data stays unresolved.
function pathValues(
  node: ts.Expression,
  checker: ts.TypeChecker,
  aliases: Map<string, string>,
  evaluating = new Set<ts.Node>(),
): string[] {
  if (ts.isStringLiteralLike(node)) return [node.text];
  if (ts.isParenthesizedExpression(node) || ts.isAsExpression(node) || ts.isSatisfiesExpression(node)
    || ts.isNonNullExpression(node)) {
    return pathValues(node.expression, checker, aliases, evaluating);
  }
  if (ts.isIdentifier(node)) {
    const initializer = constInitializer(node, checker);
    if (!initializer || evaluating.has(initializer)) return [];
    evaluating.add(initializer);
    const values = pathValues(initializer, checker, aliases, evaluating);
    evaluating.delete(initializer);
    return values;
  }
  if (ts.isTemplateExpression(node)) {
    return node.templateSpans.reduce((prefixes, { expression, literal }) => {
      const values = pathValues(expression, checker, aliases, evaluating);
      return prefixes.flatMap((prefix) => (values.length ? values : ['']).map((value) => prefix + value + literal.text));
    }, [node.head.text]);
  }
  if (ts.isConditionalExpression(node)) {
    return [...pathValues(node.whenTrue, checker, aliases, evaluating), ...pathValues(node.whenFalse, checker, aliases, evaluating)];
  }
  if (ts.isBinaryExpression(node) && node.operatorToken.kind === ts.SyntaxKind.PlusToken) {
    const left = pathValues(node.left, checker, aliases, evaluating);
    const right = pathValues(node.right, checker, aliases, evaluating);
    return (left.length ? left : ['']).flatMap((prefix) => (right.length ? right : ['']).map((suffix) => prefix + suffix));
  }
  if (ts.isObjectLiteralExpression(node)) {
    const pathname = node.properties.find((prop) => prop.name &&
      (ts.isIdentifier(prop.name) || ts.isStringLiteral(prop.name)) && prop.name.text === 'pathname');
    if (pathname && ts.isPropertyAssignment(pathname)) return pathValues(pathname.initializer, checker, aliases, evaluating);
    if (pathname && ts.isShorthandPropertyAssignment(pathname)) {
      const value = checker.getShorthandAssignmentValueSymbol(pathname)?.valueDeclaration;
      if (value && ts.isVariableDeclaration(value) && value.initializer && !evaluating.has(value.initializer)) {
        evaluating.add(value.initializer);
        const values = pathValues(value.initializer, checker, aliases, evaluating);
        evaluating.delete(value.initializer);
        return values;
      }
    }
  }
  if (isHandoffPathCall(node, aliases)) return ['/assisted-w4'];
  if (ts.isCallExpression(node) && node.arguments[0]
    && ['generatePath', 'createPath'].includes(callName(node.expression, aliases) ?? '')) {
    return pathValues(node.arguments[0], checker, aliases, evaluating);
  }
  return [];
}

function resolvesToAssistedPath(value: string): boolean {
  try {
    // Resolving from the root also catches route-relative targets that could
    // reach the handoff from a root route.
    return isAssistedW4Path(new URL(value, 'https://payroll.example/').pathname);
  } catch {
    return false;
  }
}


function documentNavigationReceiver(node: ts.Expression): string | undefined {
  if (ts.isPropertyAccessExpression(node) && ['assign', 'replace'].includes(node.name.text)) {
    const receiver = node.expression.getText();
    if (['assistedW4Navigation', 'window.location', 'location'].includes(receiver)) return receiver;
  }
  return undefined;
}

function findForbiddenNavigations(file: ts.SourceFile, checker: ts.TypeChecker, relativePath: string): string[] {
  const aliases = importedNames(file);
  const navigateNames = new Set<string>();
  const collectNavigateNames = (node: ts.Node): void => {
    if (ts.isVariableDeclaration(node) && ts.isIdentifier(node.name) && node.initializer &&
      ts.isCallExpression(node.initializer) && callName(node.initializer.expression, aliases) === 'useNavigate') {
      navigateNames.add(node.name.text);
    }
    ts.forEachChild(node, collectNavigateNames);
  };
  collectNavigateNames(file);

  const violations: string[] = [];
  const visit = (node: ts.Node): void => {
    let destination: ts.Expression | undefined;
    if (ts.isCallExpression(node) && node.arguments[0]) {
      const receiver = documentNavigationReceiver(node.expression);
      const name = callName(node.expression, aliases);
      const allowedHandoff = relativePath === handoffFile && receiver === 'assistedW4Navigation'
        && name === 'replace' && isHandoffPathCall(node.arguments[0], aliases);
      const isNavigateCall = name === 'navigate' || (ts.isIdentifier(node.expression) && navigateNames.has(node.expression.text));
      if (!allowedHandoff && (receiver || isNavigateCall)) destination = node.arguments[0];
    } else if (ts.isJsxOpeningElement(node) || ts.isJsxSelfClosingElement(node)) {
      if (supportedLinks.has(callName(node.tagName, aliases) ?? '')) {
        const to = node.attributes.properties.find(
          (attr): attr is ts.JsxAttribute => ts.isJsxAttribute(attr) && ts.isIdentifier(attr.name) && attr.name.text === 'to',
        )?.initializer;
        if (to && ts.isStringLiteral(to)) destination = to;
        if (to && ts.isJsxExpression(to)) destination = to.expression;
      }
    }

    if (destination && pathValues(destination, checker, aliases).some(resolvesToAssistedPath)) {
      const { line } = file.getLineAndCharacterOfPosition(destination.getStart(file));
      violations.push(`${relativePath}:${line + 1} ${destination.getText(file)}`);
    }
    ts.forEachChild(node, visit);
  };
  visit(file);
  return violations;
}

const options: ts.CompilerOptions = { allowJs: true, jsx: ts.JsxEmit.Preserve, noLib: true, noResolve: true, types: [] };

function sourceOnlyHost(): ts.CompilerHost {
  const host = ts.createCompilerHost(options);
  // Local binding information is enough for this check. Skip dependency lookup.
  host.resolveModuleNameLiterals = (imports) => imports.map(() => ({ resolvedModule: undefined }));
  return host;
}

function scanSnippet(source: string, filename = 'fixture.tsx'): string[] {
  const host = sourceOnlyHost();
  const file = ts.createSourceFile(filename, source, ts.ScriptTarget.Latest, true);
  host.getSourceFile = (name) => name === filename ? file : undefined;
  const program = ts.createProgram([filename], options, host);
  return findForbiddenNavigations(file, program.getTypeChecker(), filename);
}

describe('assisted W-4 navigation source guard', () => {
  it.each([
    "navigate('/assisted-w4')",
    "<Link to='https://payroll.example//assisted-w4/' />",
    "const handoff = '/assisted-w4#handoff=safe'; navigate(handoff)",
    "const slug = 'assisted-w4'; const handoff = `/${slug}?step=${step}`; router.navigate(handoff)",
    "const pathname = '/assisted-w4'; navigate({ pathname })",
    "const handoff = { pathname: '/assisted-w4' }; router.navigate(handoff)",
    "navigate(ok ? '/assisted-w4' : '/login')",
    "navigate(assistedW4HandoffPath(grant))",
    "import { assistedW4HandoffPath as handoff } from './services/w4-assisted'; navigate(handoff(grant))",
    "navigate(generatePath('/assisted-w4/:step', { step }))",
    "<Link to='/ASSISTED%2DW4/' />",
    "<NavLink to={`/assisted-w4#handoff=${grant}`} />",
    "<Navigate to={createPath({ pathname: '/assisted-w4' })} replace />",
    "import { Link as RouteLink } from 'react-router'; <RouteLink to='/assisted-w4' />",
    "const go = useNavigate(); go('/assisted-w4')",
    "window.location.replace('/assisted-w4')",
  ])('flags a destination in %s', (source) => {
    expect(scanSnippet(source)).toHaveLength(1);
  });

  it.each([
    "<Link data-help='/assisted-w4' to='/help' />",
    "<Route path='/assisted-w4' element={<AssistedW4SignPage />} />",
    "const helperText = 'navigate(\"/assisted-w4\")'; // <Link to='/assisted-w4' />",
    "navigate('/help', { state: { tooltip: '/assisted-w4' } })",
    "navigate('/assisted-w4-help'); <Link to='/app/assisted-w4s' />",
    "const handoff = '/assisted-w4'; function go() { const handoff = '/help'; navigate(handoff); }",
  ])('ignores non-handoff code in %s', (source) => {
    expect(scanSnippet(source)).toEqual([]);
  });

  it('allows only the manager handoff to use the full-document helper for assisted W-4', () => {
    const handoff = 'assistedW4Navigation.replace(assistedW4HandoffPath(grant))';
    expect(scanSnippet(handoff, handoffFile)).toEqual([]);
    expect(scanSnippet(handoff)).toHaveLength(1);
    expect(scanSnippet("assistedW4Navigation.replace('/assisted-w4')", handoffFile)).toHaveLength(1);
    expect(scanSnippet("navigate('/assisted-w4')", handoffFile)).toHaveLength(1);
  });

  it('keeps assisted W-4 destinations out of same-document navigation in web/src', () => {
    const files = ts.sys.readDirectory(srcDir, ['.ts', '.tsx', '.js', '.jsx', '.mts', '.cts', '.mjs', '.cjs'])
      .filter((file) => !/\.(?:test|spec)\.[cm]?[jt]sx?$/.test(file) && !/\.d\.[cm]?ts$/.test(file));
    const program = ts.createProgram(files, options, sourceOnlyHost());
    const checker = program.getTypeChecker();
    const violations = program.getSourceFiles().flatMap(
      (file) => findForbiddenNavigations(file, checker, path.relative(srcDir, file.fileName)),
    );
    expect(violations, 'Assisted W-4 must use the manager’s full-document handoff.').toEqual([]);
  }, SOURCE_PROGRAM_TIMEOUT_MS);
});
