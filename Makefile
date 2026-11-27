.PHONY: test test-fast check check-fast

# Ruby only: loads the core on its own and installs the host-bound files into a toy dialect.
test-fast:
	ruby -Ilib -Itest -e 'Dir.glob("test/test_*.rb").sort.each { |f| require "./#{f}" }'

# The names the raj-dev hooks call (dsl-check runs check-fast), same as r2r-laws and the dialects.
check-fast: test-fast

check: test-fast

test: check
