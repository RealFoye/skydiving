.PHONY: help app doctor test brain
help:
	@echo "make app | make doctor | make test | make brain"
app:
	./scripts/install.sh
doctor:
	./scripts/check.sh
test:
	@if [ ! -x .venv/bin/python ]; then ./scripts/install.sh --brain --isolated; fi
	@if .venv/bin/python -m pip --version >/dev/null 2>&1; then .venv/bin/python -m pip install -e '.[dev]'; else uv pip install --python .venv/bin/python -e '.[dev]'; fi
	.venv/bin/python -m pytest -p no:cacheprovider
	./app/scripts/test.sh
brain:
	.venv/bin/python -m freefall.cli serve --provider fake:demo
