# Contributing to ZPM

## Issues

Search the [issue tracker](https://github.com/awf-project/zpm/issues) before opening a new issue. For a bug, include the ZPM version or commit, your operating system, your Zig version, and the steps to reproduce the problem. Describe what you expected and what happened. For a feature request, describe the problem, your proposed solution, and any alternatives you considered.

## Development setup

Install Make, a C compiler (GCC or Clang), and the Zig version pinned in the [CI workflow](.github/workflows/ci.yaml). The functional tests also use Bash, `jq`, Python 3, and curl.

Fork `awf-project/zpm` on GitHub and replace `your-username` with your account name.

```bash
git clone --recurse-submodules https://github.com/your-username/zpm.git
cd zpm
make build
```

## Checks before opening a pull request

ZPM builds against the Trealla Prolog submodule in `ffi/trealla/`. If you already cloned the repository without submodules, run `git submodule update --init --recursive` before building.

`make test` runs inline Zig unit tests. `make functional-test` builds the binary and exercises the MCP server, upgrade flow, and CLI. `make quality` runs the formatting check and both test suites. Use `make fmt` to apply formatting changes.

## Pull requests

1. Create a feature branch in your fork and keep the change focused.
2. Add tests for new behavior or a regression test for a bug fix. Run `make quality` from the repository root.
3. Use [Conventional Commits](https://www.conventionalcommits.org/) with a short imperative subject.
4. Push your branch and open a pull request. Explain the change, link any related issue, and list the checks you ran.

When behavior changes, update the relevant guides. Guides and architecture decision records live under `content/zpm/` in the [shared AWF documentation repository](https://github.com/awf-project/awf-project.github.io/tree/main/content/zpm). Run `make check` from that repository’s root and link the documentation pull request to the code change.
