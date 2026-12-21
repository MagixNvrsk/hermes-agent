# Autonomous Team Mode — Roadmap and Build Boundaries

This roadmap governs the Autonomous Team Mode work in this repository and its companion standalone plugin. It is also the source of truth for what may run on GitHub-hosted CI.

## Non-negotiable build boundary

**The full Hermes application is built, tested, and packaged on the user's local Windows computer.** The local checkout synchronizes from GitHub and runs the repository's local build scripts. GitHub-hosted runners must not be used to compile, package, release, or run the full Hermes application.

The purpose of hosted CI is narrowly scoped validation of the standalone Autonomous Team plugin—not validation or rebuilding of the Hermes product.

### Allowed GitHub Actions work

Only lightweight plugin-scoped jobs are allowed:
- Node.js unit and contract tests for plugin-owned code.
- JavaScript/TypeScript type checks and lint for plugin-owned code.
- Plugin manifest, package metadata, API compatibility, and distribution-layout validation.
- Small adapter-contract tests using mocks or fixtures, without booting or building Hermes.
- Documentation/link checks limited to files changed in the plugin repository, when inexpensive.

Hosted jobs must use a supported Node.js version, dependency caching where practical, bounded timeouts, and the smallest necessary matrix. Prefer one Node.js platform unless a concrete compatibility requirement justifies another.

### Forbidden GitHub Actions work

Do not use hosted runners for:
- Full Hermes Python test suites, Python lint/health sweeps, Rust builds/tests, desktop/Electron builds, or full repository JS/TS workspace suites.
- Full Hermes dependency/toolchain installation or multi-OS/multi-architecture matrices for the application.
- Windows/macOS/Linux application packaging, installers, release artifacts, or deployment.
- Retrying failed jobs from the upstream Hermes/full-repository CI as a substitute for plugin validation.
- Re-running an entire historical workflow merely to obtain a green check.

If a plugin change genuinely requires validating a Hermes host integration, write a small isolated adapter-contract test. The complete host application test remains local.

## Workflow change policy

Before adding or editing any GitHub Actions workflow:
1. Inspect every trigger and every job dependency.
2. Scope path filters to plugin-owned source, tests, manifests, and the small adapter contract. Avoid broad repository-wide triggers.
3. Ensure each command operates only on the plugin package. A workflow must not call Hermes-wide check, test, build, packaging, or release commands.
4. Keep the runner count and matrix minimal. Do not add OS/architecture coverage without a demonstrated plugin-specific need.
5. Check the resulting workflow graph—not just the YAML name—before committing.
6. If a change touches only Hermes application code or unrelated documentation, do not start plugin CI. Shared plugin API/adapter contract changes are the only expected cross-boundary exception.

Do not change or disable upstream workflows just to hide failures. Do not weaken tests or mark failing jobs successful. If broad upstream CI is still present in this fork, treat it as upstream-owned and do not manually rerun its failed jobs for this project.

## Local Hermes build and verification

The user's Windows machine is the authoritative environment for full Hermes validation:
- Synchronize the local working copy from the GitHub branch using the documented fast-forward-only process.
- Stop if the worktree is dirty or branches have diverged; do not reset, rebase, or force-push automatically.
- Run the repository's local build script for type checks, UI tests, desktop platform tests, desktop build, and optional Windows packaging.
- Keep full logs and publish build reports to the dedicated build-reports branch as documented by the local build tooling.
- A local build result must be reported with the exact commit SHA, exit code, and report link. Never infer success from a missing log or a process that disappeared.
- Full Hermes builds and tests remain local even when GitHub-hosted CI is green.

## Current project status

- The Autonomous Team Mode work is tracked in PR #1 on feature/autonomous-team-mode.
- PR #1 must remain open and Draft until the user explicitly authorizes a status change.
- The current implementation includes Developer → Tester → Reviewer orchestration, handoff history, review/test outcome markers, persistence/recovery, and desktop UI integration; changes must preserve those behaviours.
- The companion standalone plugin is developed and validated separately. Keep plugin orchestration logic independent of private Hermes Desktop internals; use a versioned host adapter for host capabilities.
- Do not claim that plugin-only CI validates the complete Hermes application.

## Delivery sequence

### Phase 1 — Stabilize the plugin contract
- Define the versioned Hermes host adapter surface required for agent dispatch, completion, stop, room/session access, and recovery.
- Keep the orchestration state machine framework-independent and testable without Hermes.
- Document compatibility and failure semantics for every adapter operation.

### Phase 2 — Plugin-only quality gate
- Add or retain Node.js tests for state transitions, retries, persistence, recovery, cancellation, and reviewer approval.
- Add type/lint and package/manifest validation.
- Verify the workflow path filters and commands are plugin-only.
- Confirm that plugin CI never invokes full Hermes test or build commands.

### Phase 3 — Host integration
- Integrate through the documented adapter only; do not import private Hermes Desktop modules from the standalone plugin.
- Test adapter contracts with lightweight fixtures in hosted CI.
- Run end-to-end integration and desktop behaviour checks locally against the full Hermes checkout.

### Phase 4 — Local acceptance and release readiness
- Run the full Hermes local validation/build on Windows.
- Verify recovery after application restart, repeated Developer/Tester/Reviewer handoffs, failure loops, and UI history.
- Record exact commit, local test/build outcomes, and known limitations.
- Keep PR #1 Draft until the user explicitly approves moving it forward.

## Decision rule

When uncertain where a check belongs, ask: **does it validate the standalone plugin in isolation, or does it build/test Hermes itself?** The former may run on GitHub if lightweight; the latter runs locally. Cost or convenience is not a reason to move a full Hermes build to hosted CI.