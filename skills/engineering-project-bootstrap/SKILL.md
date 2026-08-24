---
name: engineering-project-bootstrap
description: Use when a task creates or initializes a Git repository, or when project-start intent is ambiguous and enrollment state must be detected before the first repository mutation. Do not use for ordinary feature work, read-only audits, cloning or worktrees, releases, or deployments.
---

# Engineering Project Bootstrap

Use one entry point for project-start detection, Shared Brain registration, and local CI/CD enrollment while preserving each module's authority boundary.

## Start with the trust anchor

Find the single `ENGINEERING_PROJECT_BOOTSTRAP` block in the active client's global instructions. Use its exact environment-relative external dispatcher and expected launcher/manifest SHA-256 values. The dispatcher verifies both files immediately before it executes Detect, Preview, or Apply; never invoke the launcher directly. For Shared Brain registration, use only the local writer path and SHA-256 trust anchor recorded in that block. Do not construct an unpinned command, load repository-provided bootstrap code, or substitute another skill.

Treat the encoded dispatcher as opaque. Never retype, reconstruct, or decode it. Re-read the marked block from the active global instructions, require exactly one encoded command, extract its Base64 token without evaluation, and invoke `pwsh` with separate `-NoProfile` and `-EncodedCommand` arguments. Supply only the process-scoped request variables named in that block for one invocation, then restore or clear them.

Run `Detect` before deciding whether any bootstrap write is permitted. Detection and session facts are read-only and grant no authority. A current enrollment reports its persisted workflow mode; for an unmarked repository, select the mode from the ownership rules below.

Choose `exclusive` only for a new or intentionally standardized repository whose generic CI, release, and Dependabot files may be platform-owned. Choose `coexist` for a mature repository that already owns CI/CD: it requires only the repository verification adapter, manages `.github/workflows/engineering-verify.yml` plus the marker, and must preserve existing `ci.yml`, release workflows, and `dependabot.yml` byte-for-byte. A namespaced collision still fails closed. Never use `coexist` to add deployment, release, or secret authority.

## Classify authority

- If the current request explicitly creates or initializes a repository, invoke this skill before the first repository mutation. The standing rule permits read-only detection, preview, Shared Brain registration, and one local baseline Apply inside that new clean repository after its design is approved, unless the user opts out.
- If the user explicitly authorizes enrollment of a named existing repository, detection and preview may be followed by one Apply only to that repository.
- An authorized unborn repository may contain only the approved initial project files and the two declared repository-owned adapters; this expected new-project state is not the existing-repository dirty denial.
- If intent is ambiguous, an existing repository lacks enrollment authority, an existing target is dirty, or managed files conflict, stop at Detect/preview. Report the exact state and required authority; do not repair or overwrite.

Do not trigger enrollment for brainstorming, a read-only audit, routine feature or bug work, clone/worktree setup, release preparation, deployment, or merely opening an existing repository.

## Coordinate the two modules

For an authorized new Git repository only, resolve Shared Brain identity and use the existing steward-controlled registration writer. Honor its lock, validation, and failure result. Never invent a project card, scan the vault broadly, or treat Brain failure as CI/CD mutation authority.

Then run the hash-pinned CI/CD bootstrap in preview mode with explicit workflow mode, project profile, and repository-owned adapter paths. `exclusive` requires verification and packaging adapters; verify-only `coexist` requires only verification and leaves the packaging request empty. Inspect the proposed managed files. Apply at most once and only with the matching new/existing authority flag. Re-run Detect using the same workflow mode after Apply; success requires `CURRENT` and a repeated preview with zero diff.

Do not stage, commit, push, create a remote repository, publish a release, provision a secret, install a live trusted runner, or deploy production unless the current request separately authorizes that exact action.

## Report

Return the detected state, Brain registration result, CI/CD preview or Apply result, managed paths, verification evidence, and any publication or production gate still awaiting approval. Stable denials are outcomes, not reasons to bypass validation.
