/**
 * Flags height, padding and background classes passed to the shared buttons.
 *
 * Size and color belong to the button's `size` and `variant` props, so every
 * button of one kind looks the same on every screen. A one-off `min-h-11` or
 * `bg-green-600` drifts from the rest and, on EmpButton, often does nothing at
 * all (unlayered .emp-btn rules beat Tailwind's layered utilities).
 *
 * Checks every string the className can produce: plain strings, template
 * literals, and the arguments of cn()/clsx() including both sides of && and ?:.
 */

const BUTTONS = new Set(['Button', 'ButtonLink', 'EmpButton', 'EmpButtonLink']);

// After variants (sm:, hover:, pointer-coarse:, …) and a leading ! are removed.
const RULES = [
  { kind: 'height', test: /^(?:min-h|max-h|h)-/, fix: 'use size="sm" | "md" | "lg"' },
  { kind: 'padding', test: /^(?:p|px|py|pt|pb|pl|pr|ps|pe)-/, fix: 'use the size prop (or detail on EmpButton)' },
  { kind: 'background', test: /^bg-/, fix: 'use a variant (success, warning, danger, secondary, …)' },
];

function baseClass(token) {
  const parts = token.split(':');
  return parts[parts.length - 1].replace(/^!/, '').replace(/!$/, '');
}

function collectStrings(node, out) {
  if (!node) return;
  switch (node.type) {
    case 'Literal':
      if (typeof node.value === 'string') out.push({ node, text: node.value });
      break;
    case 'TemplateLiteral':
      for (const quasi of node.quasis) out.push({ node, text: quasi.value.cooked ?? '' });
      for (const expr of node.expressions) collectStrings(expr, out);
      break;
    case 'JSXExpressionContainer':
      collectStrings(node.expression, out);
      break;
    case 'CallExpression':
      for (const arg of node.arguments) collectStrings(arg, out);
      break;
    case 'LogicalExpression':
      collectStrings(node.left, out);
      collectStrings(node.right, out);
      break;
    case 'ConditionalExpression':
      collectStrings(node.consequent, out);
      collectStrings(node.alternate, out);
      break;
    case 'ArrayExpression':
      for (const el of node.elements) collectStrings(el, out);
      break;
    case 'ObjectExpression':
      // clsx({ 'min-h-11': cond })
      for (const prop of node.properties) {
        if (prop.type === 'Property') collectStrings(prop.key, out);
      }
      break;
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
        collectStrings(classAttr.value, strings);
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
