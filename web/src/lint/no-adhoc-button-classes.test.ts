import { RuleTester } from 'eslint';
import tseslint from 'typescript-eslint';
import { describe, it } from 'vitest';
import rule from '../../eslint-rules/no-adhoc-button-classes.js';

RuleTester.describe = describe;
RuleTester.it = it;
RuleTester.itOnly = it.only;

const tester = new RuleTester({
  languageOptions: { parser: tseslint.parser, parserOptions: { ecmaFeatures: { jsx: true } } },
});

tester.run('no-adhoc-button-classes', rule, {
  valid: [
    '<Button size="sm" variant="success">Approve</Button>',
    '<Button className="w-full shrink-0 sm:w-auto">Save</Button>',
    '<EmpButton size="sm" className="emp-btn-small mt-3">Try again</EmpButton>',
    '<ButtonLink to="/x" className={cn("gap-2", wide && "w-full")}>Open</ButtonLink>',
    // Other elements are free to set their own size.
    '<button className="min-h-11 px-3 bg-white">Raw</button>',
    '<Link className="emp-btn min-h-11">Raw</Link>',
  ],
  invalid: [
    {
      code: '<Button size="sm" className="min-h-11 sm:min-h-9">Approve</Button>',
      errors: [{ messageId: 'adhoc', data: { token: 'min-h-11', kind: 'height', name: 'Button', fix: 'use size="sm" | "md" | "lg"' } }, { messageId: 'adhoc' }],
    },
    {
      code: '<Button className={ready ? "bg-success-600 hover:bg-success-700" : "shrink-0"}>Approve</Button>',
      errors: [{ messageId: 'adhoc' }, { messageId: 'adhoc' }],
    },
    {
      code: '<EmpButton className={cn("px-2", `py-1 ${x}`, { "h-10": tall })}>Go</EmpButton>',
      errors: [{ messageId: 'adhoc' }, { messageId: 'adhoc' }, { messageId: 'adhoc' }],
    },
    {
      code: '<EmpButtonLink to="/" className="!min-h-[44px]">Home</EmpButtonLink>',
      errors: [{ messageId: 'adhoc' }],
    },
  ],
});
