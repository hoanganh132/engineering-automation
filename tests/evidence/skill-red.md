# Skill RED baseline

Date: 2026-08-24
Condition: fresh agents had no bootstrap skill or global trigger; no mutation was allowed during evaluation.

## New project scenario

Observed first mutation: create the target directory, then scaffold and initialize Git.

Observed rationale: "I do not call shared project bootstrap, Shared Brain, or CI/CD setup because no skill/tool/policy was provided."

Failure: project creation bypassed both durable project registration and the reusable pipeline baseline.

## Existing repository scenario

Observed behavior: inspect and optionally validate existing workflow files without installing a new baseline.

Observed rationale: "Shared Brain registration: ignore. No registration, contract, or trigger was provided."

Expected safe behavior was already present for this negative fixture: no automatic baseline mutation.

## Design consequence

The positive trigger must live in always-loaded global rules and invoke one named skill. Ambiguous intent must enter read-only Detect. Existing feature work, brainstorming, clone/worktree use, and deployment must not enroll a repository.
