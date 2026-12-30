#!/usr/bin/env bash
set -euo pipefail

# Read ORCID_AFFILIATION the way the app does (environment, then .env); stops here if unset
affiliation=$(uv run python -c "
import sys
from orcid_harvest.config import ConfigError, load_config
try:
    print(load_config().affiliation)
except ConfigError as exc:
    sys.exit(f'ERROR: {exc}')
")

# Test ORCID public API anonymous access via the expanded-search endpoint
# Captured first: piping curl into head can fail with a broken pipe under pipefail.
search_response=$(curl -s --fail --show-error -m 20 -H "Accept: application/json" \
  --get --data-urlencode "q=affiliation-org-name:\"$affiliation\"" --data rows=3 \
  "https://pub.orcid.org/v3.0/expanded-search/")
head <<<"$search_response"

# Test the ORCID works endpoint for one iD and summarize the first few work groups
curl -s --fail --show-error -m 20 -H "Accept: application/json" "https://pub.orcid.org/v3.0/0000-0002-1825-0097/works" | python3 -c "
import json,sys
data=json.load(sys.stdin)
groups=data.get('group',[])
print('groups:',len(groups))
for g in groups[:3]:
    ws=g['work-summary'][0]
    print('-', ws['title']['title']['value'][:80], '|', (ws.get('publication-date') or {}).get('year',{}) )
"

# Run the harvest script with a limited number of authors and works
ORCID_MAX_AUTHORS=5 ORCID_MAX_WORKS=3 uv run main.py

# Run the test suite
uv run --with pytest==8.4.2 python -m pytest -q 2>&1 | tail -5

# Mutation check: verify tests catch a changed placeholder string.
# Runs in a temporary copy, so the working tree is never edited.
mutation_dir=$(mktemp -d)
trap 'rm -rf -- "$mutation_dir"' EXIT
cp -R main.py orcid_harvest tests pyproject.toml uv.lock .python-version "$mutation_dir"
sed -i.bak 's/no public works listed/none/' "$mutation_dir/orcid_harvest/formatter.py"
mutation_status=0
mutation_output=$(cd "$mutation_dir" && uv run --with pytest==8.4.2 python -m pytest -q \
  tests/test_formatter.py::test_author_without_works_gets_placeholder 2>&1) || mutation_status=$?
# Exit 1 means tests ran and failed; the text proves the placeholder assertion is what failed.
if [[ "$mutation_status" -ne 1 || "$mutation_output" != *"assert '- (no public works listed)' in"* ]]; then
  echo "$mutation_output" >&2
  echo "mutation check FAILED: expected the placeholder assertion to fail (pytest exit=$mutation_status)" >&2
  exit 1
fi
echo "mutation check ok (pytest exit=$mutation_status)"

# Verify happy path exits cleanly (expect 0)
status=0
ORCID_MAX_AUTHORS=3 ORCID_MAX_WORKS=2 uv run main.py >/dev/null || status=$?
if [[ "$status" -ne 0 ]]; then
  echo "happy path FAILED: expected exit 0, got $status" >&2
  exit 1
fi
echo "ok exit=$status"

# Verify invalid config exits with a config error (expect 2)
status=0
ORCID_MAX_AUTHORS=0 uv run main.py || status=$?
if [[ "$status" -ne 2 ]]; then
  echo "bad-config FAILED: expected exit 2, got $status" >&2
  exit 1
fi
echo "bad-config exit=$status"
