# Contributing

Thanks for taking an interest in `keyfob`! Bug reports, small improvements, and fixes are very welcome.

## Setup

```bash
python3 -m venv .venv
.venv/bin/pip install -e ".[dev]"
```

## Running checks

```bash
# Python unit tests & Swift<->CLI contract tests
.venv/bin/python -m pytest --cov=keyfob

# Linting & type checks
.venv/bin/ruff check .
.venv/bin/mypy keyfob --ignore-missing-imports

# Shell scripts
shellcheck macos/build.sh macos/package_dmg.sh macos/install_launch_agent.sh macos/Tests/run_tests.sh

# macOS app build & Swift unit tests (macOS only)
./macos/build.sh
./macos/Tests/run_tests.sh
```

## Key design invariants

- **`stdout` is data, `stderr` is diagnostics:** Keep `--json` commands producing clean JSON on `stdout` only.
- **Exit-code contract:** `Keyfob.app` branches strictly on `ExitCode` (`keyfob/errors.py` ↔ `macos/Sources/KeyfobApp/KeyfobExit.swift`), never by string-matching CLI output.
- **Keep tests hermetic:** Never read or write the developer's real `~/.aws` or `~/.config/keyfob` in tests (`tests/conftest.py` enforces this).
- **Command Line Tools compatibility:** Keep SwiftUI views compatible with macOS 13 and bare `swiftc` under Command Line Tools (use `@ObservedObject` view models instead of `@State` macros so contributors do not need full Xcode installed).
