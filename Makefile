PYTHON ?= python3
CORE := Packages/Core

.PHONY: build test lint format context check

build:
	swift build --package-path $(CORE)

test:
	swift test --package-path $(CORE)

lint:
	swift format lint --strict --recursive $(CORE)/Sources $(CORE)/Tests $(CORE)/Package.swift

format:
	swift format -i --recursive $(CORE)/Sources $(CORE)/Tests $(CORE)/Package.swift

context:
	$(PYTHON) .agents/bootstrap/scripts/gen-context.py

# The local check of record (decision 0009): everything CI would run.
check: lint test
	$(PYTHON) .agents/bootstrap/scripts/validate-local-work-items.py
	.agents/bootstrap/bootstrap validate
