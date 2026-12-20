/**
 * Flags height, padding and background classes passed to the shared buttons.
 *
 * Size and color belong to the button's `size` and `variant` props, so every
 * button of one kind looks the same on every screen. A one-off `min-h-11` or
 * `bg-green-600` drifts from the rest and, on EmpButton, often does nothing at
 * all (unlayered .emp-btn rules beat Tailwind's layered utilities).
 *
 * Checks every string the className can produce: plain strings, template
 * literals, `+` concatenation, TS as/satisfies/! wrappers, same-file `const` names,
 * and the arguments of cn()/clsx() including object keys and both sides of && and ?:.
 */

const BUTTONS = new Set(['Button', 'ButtonLink', 'EmpButton', 'EmpButtonLink']);

// After variants (sm:, hover:, pointer-coarse:, …) and a leading ! are removed.
const RULES = [
  { kind: 'height', test: /^(?:min-h|max-h|h|size)-/, fix: 'use size="sm" | "md" | "lg" | "icon"' },
  { kind: 'padding', test: /^(?:p|px|py|pt|pb|pl|pr|ps|pe)-/, fix: 'use the size prop (or detail on EmpButton)' },
  { kind: 'background', test: /^bg-/, fix: 'use a variant (success, warning, danger, secondary, …)' },
];

function baseClass(token) {
  const parts = token.split(':');
  return parts[parts.length - 1].replace(/^!/, '').replace(/!$/, '');
}

/** The initializer of a same-file `const NAME = …` the identifier refers to, if any. */
function constInit(context, identifier) {
  let scope = context.sourceCode.getScope(identifier);
  while (scope) {
    const variable = scope.set.get(identifier.name);
    if (variable) {
      const def = variable.defs[0];
      if (def && def.type === 'Variable' && def.parent && def.parent.kind === 'const' && def.node.init) return def.node.init;
      return null;
    }
    scope = scope.upper;
  }
  return null;
}

function collectStrings(context, node, out, seen = new Set()) {
  if (!node || seen.has(node)) return;
  seen.add(node);
  const walk = (child) => collectStrings(context, child, out, seen);
  switch (node.type) {
    case 'Literal':
      if (typeof node.value === 'string') out.push({ node, text: node.value });
      break;
    case 'TemplateLiteral':
      for (const quasi of node.quasis) out.push({ node, text: quasi.value.cooked ?? '' });
      node.expressions.forEach(walk);
      break;
    case 'JSXExpressionContainer':
      walk(node.expression);
      break;
    case 'CallExpression':
      node.arguments.forEach(walk);
      break;
    case 'LogicalExpression':
    case 'BinaryExpression':
      walk(node.left);
      walk(node.right);
      break;
    case 'ConditionalExpression':
      walk(node.consequent);
      walk(node.alternate);
      break;
    case 'ArrayExpression':
      node.elements.forEach(walk);
      break;
    case 'ObjectExpression':
      // clsx({ 'min-h-11': cond }). An unquoted key is its own name, never a const to look up.
      for (const prop of node.properties) {
        if (prop.type === 'Property' && (prop.computed || prop.key.type !== 'Identifier')) walk(prop.key);
      }
      break;
    case 'TSAsExpression':
    case 'TSSatisfiesExpression':
    case 'TSNonNullExpression':
    case 'TSTypeAssertion':
      walk(node.expression);
      break;
    case 'Identifier': {
      // const SMALL_BUTTON = 'min-h-11 sm:min-h-9'; … className={SMALL_BUTTON}
      const init = constInit(context, node);
      if (init) {
        const found = [];
        collectStrings(context, init, found, seen);
        // Report at the use, so each button counts once and the message points at it.
        for (const item of found) out.push({ node, text: item.text });
      }
      break;
    }
    default:
      break;
  }
}

/** @type {import('eslint').Rule.RuleModule} */
export default {
  meta: {
    type: 'suggestion',
    docs: { description: 'Disallow ad-hoc height, padding and background classes on shared buttons' },
    schema: [],
    messages: {
      adhoc: '"{{token}}" sets the {{kind}} of <{{name}}> by hand; {{fix}}.',
    },
  },
  create(context) {
    return {
      JSXOpeningElement(node) {
        if (node.name.type !== 'JSXIdentifier' || !BUTTONS.has(node.name.name)) return;
        const classAttr = node.attributes.find((attr) => attr.type === 'JSXAttribute' && attr.name.name === 'className');
        if (!classAttr || !classAttr.value) return;
        const strings = [];
        collectStrings(context, classAttr.value, strings);
        for (const { node: strNode, text } of strings) {
          for (const token of text.split(/\s+/).filter(Boolean)) {
            const base = baseClass(token);
            const rule = RULES.find((r) => r.test.test(base));
            if (rule) {
              context.report({ node: strNode, messageId: 'adhoc', data: { token, kind: rule.kind, name: node.name.name, fix: rule.fix } });
            }
          }
        }
      },
    };
  },
};
