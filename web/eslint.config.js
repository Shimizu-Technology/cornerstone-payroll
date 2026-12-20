import js from '@eslint/js'
import globals from 'globals'
import reactHooks from 'eslint-plugin-react-hooks'
import reactRefresh from 'eslint-plugin-react-refresh'
import tseslint from 'typescript-eslint'
import { defineConfig, globalIgnores } from 'eslint/config'
import noAdhocButtonClasses from './eslint-rules/no-adhoc-button-classes.js'

export default defineConfig([
  globalIgnores(['dist']),
  {
    files: ['**/*.{ts,tsx}'],
    extends: [
      js.configs.recommended,
      tseslint.configs.recommended,
      reactRefresh.configs.vite,
    ],
    plugins: {
      'react-hooks': reactHooks,
    },
    rules: {
      'react-hooks/rules-of-hooks': 'error',
      'react-hooks/exhaustive-deps': 'warn',
      'no-useless-assignment': 'off',
      'preserve-caught-error': 'off',
    },
    languageOptions: {
      ecmaVersion: 2020,
      globals: globals.browser,
    },
  },
  {
    // Shared button sizes and colors (timekeeping UX plan, W-A). Scoped to the employee app,
    // supervisor and timekeeping screens first; widen it once those stay clean.
    // Hits that would change a button's rendered size are baselined in eslint-suppressions.json
    // until the screen's owner moves them onto a size prop. Fix one, then run
    // `npx eslint src --prune-suppressions` so the baseline only ever shrinks.
    files: [
      'src/employee/**/*.{ts,tsx}',
      'src/pages/supervisor/**/*.{ts,tsx}',
      'src/pages/Timekeeping*.{ts,tsx}',
      'src/pages/timekeeping-review/**/*.{ts,tsx}',
      'src/pages/timekeeping-kiosks/**/*.{ts,tsx}',
      'src/components/timekeeping/**/*.{ts,tsx}',
    ],
    ignores: [
      // TODO(W-B): the clock screen and kiosk belong to the breaks workstream (W-B), which moves
      // them onto the shared sizes; drop these two lines when that lands.
      'src/employee/clock.tsx',
      'src/employee/kiosk.tsx',
      'src/employee/kiosk/**',
    ],
    plugins: {
      'cornerstone-ui': { rules: { 'no-adhoc-button-classes': noAdhocButtonClasses } },
    },
    rules: {
      'cornerstone-ui/no-adhoc-button-classes': 'error',
    },
  },
])
