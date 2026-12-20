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
    // A const that holds only layout classes is fine.
    'const WIDE = "w-full sm:w-auto"; const el = <Button className={WIDE}>Save</Button>;',
    // Object keys that only set layout are fine, and an unquoted key is not the const of the same name.
    'const grow = "h-8"; const el = <Button className={clsx({ "w-full": wide, grow: tall })}>Save</Button>;',
    // An imported or non-const name can't be read, so it isn't guessed at.
    'let dynamic = "min-h-11"; const el = <Button className={dynamic}>Save</Button>;',
  ],
  invalid: [
    {
      // A same-file const used as the className, as in TimekeepingSchedule's old SMALL_BUTTON.
      code: 'const SMALL_BUTTON = "min-h-11 sm:min-h-9"; const el = <Button size="sm" className={SMALL_BUTTON}>Refresh</Button>;',
      errors: [{ messageId: 'adhoc', data: { token: 'min-h-11', kind: 'height', name: 'Button', fix: 'use size="sm" | "md" | "lg" | "icon"' } }, { messageId: 'adhoc' }],
    },
    {
      code: 'const BASE = "px-2"; const el = <Button className={cn(BASE, "shrink-0")}>Go</Button>;',
      errors: [{ messageId: 'adhoc' }],
    },
    {
      code: '<Button size="sm" className="size-8 p-0">x</Button>',
      errors: [{ messageId: 'adhoc' }, { messageId: 'adhoc' }],
    },
    {
      code: '<Button className={"shrink-0 " + "bg-success-600"}>Approve</Button>',
      errors: [{ messageId: 'adhoc' }],
    },
    {
      code: 'const el = <Button className={("min-h-11" as string)}>A</Button>; const b = <Button className={"py-1" satisfies string}>B</Button>; const c = <Button className={cls!}>C</Button>; const cls = "h-8";',
      errors: [{ messageId: 'adhoc' }, { messageId: 'adhoc' }, { messageId: 'adhoc' }],
    },
    {
      code: '<Button size="sm" className="min-h-11 sm:min-h-9">Approve</Button>',
      errors: [{ messageId: 'adhoc', data: { token: 'min-h-11', kind: 'height', name: 'Button', fix: 'use size="sm" | "md" | "lg" | "icon"' } }, { messageId: 'adhoc' }],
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
      // Every class in an object key counts, and a computed key is followed to its const.
      code: 'const TALL = "min-h-11"; const el = <Button className={clsx({ "h-8 px-2": small, [TALL]: tall })}>Go</Button>;',
      errors: [
        { messageId: 'adhoc', data: { token: 'h-8', kind: 'height', name: 'Button', fix: 'use size="sm" | "md" | "lg" | "icon"' } },
        { messageId: 'adhoc' },
        { messageId: 'adhoc' },
      ],
    },
    {
      code: '<EmpButtonLink to="/" className="!min-h-[44px]">Home</EmpButtonLink>',
      errors: [{ messageId: 'adhoc' }],
    },
  ],
});
