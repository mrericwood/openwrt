#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODULE_DIR="$SCRIPT_DIR/../ipratelimit/files/usr/share/ipratelimit"

total=0
passed=0
failed=0
failed_files=()

shopt -s nullglob
test_files=("$SCRIPT_DIR"/test_*.uc)
shopt -u nullglob

if [ ${#test_files[@]} -eq 0 ]; then
	echo "No test_*.uc files found in $SCRIPT_DIR"
	exit 1
fi

for test_file in "${test_files[@]}"; do
	total=$((total + 1))
	echo ">>> Running $(basename "$test_file")..."
	if ucode -L "$SCRIPT_DIR" -L "$MODULE_DIR" "$test_file"; then
		passed=$((passed + 1))
	else
		failed=$((failed + 1))
		failed_files+=("$(basename "$test_file")")
	fi
done

echo ""
echo "========================================"
echo "Total suites: $total | Passed: $passed | Failed: $failed"
if [ $failed -gt 0 ]; then
	echo "Failed suites: ${failed_files[*]}"
	echo "========================================"
	exit 1
fi
echo "All test suites passed!"
echo "========================================"
exit 0
