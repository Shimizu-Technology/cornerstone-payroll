#!/bin/bash
# Gate script for Cornerstone Payroll Frontend
# Runs all quality checks before commit/deploy

set -e

echo "🔍 Running gate checks..."
echo ""

# Change to project root
cd "$(dirname "$0")/.."

# 1. TypeScript check
echo "📘 TypeScript type checking..."
npm run typecheck
echo "✅ TypeScript: OK"
echo ""

# 2. ESLint
echo "🔎 ESLint..."
npx eslint src --ext .ts,.tsx --max-warnings 0
echo "✅ ESLint: OK"
echo ""

# 3. Unit tests
echo "🧪 Unit tests..."
if [ -n "${VITEST_MAX_WORKERS:-}" ]; then
  npm test -- --maxWorkers="$VITEST_MAX_WORKERS"
else
  npm test
fi
echo "✅ Unit tests: OK"
echo ""

# 4. Build (typecheck already passed in step 1; `npm run build` would run `tsc -b` again, ~40s)
echo "🏗️  Building..."
npm run build:bundle
echo "✅ Build: OK"
echo ""

echo "🎉 All gate checks passed!"
