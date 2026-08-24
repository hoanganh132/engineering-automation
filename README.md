# Engineering Automation

Reusable, fail-closed GitHub Actions and local project bootstrap tooling for `hoanganh132` repositories.

## Trust model

- Consumers pin reusable workflows by a full commit SHA and pass the same SHA as `automation_ref`.
- Validation runs first on a fixed GitHub-hosted runner. Project-selected runners and paths are mapped through allowlists.
- Pull-request CI has `contents: read`, no secrets, no persisted checkout credential, and no artifact publication.
- Release build and publication use separate jobs. Only the publisher receives `contents: write`, and it never checks out project source.
- Local bootstrap defaults to Detect/preview. Apply requires explicit new- or existing-repository authority and never stages, commits, pushes, or deploys.
- Claude and Codex receive byte-identical native skill packages backed by a digest-pinned local runtime.
- Claude receives a read-only `SessionStart` advisory. Codex auto-invokes through global `AGENTS.md` plus its native skill; the installer never owns Codex hooks.

## Project contract

An enrolled repository owns:

- `.engineering/pipeline.json`
- `.engineering/ci/verify.ps1`
- `.engineering/ci/package.ps1`
- `.github/workflows/ci.yml`
- `.github/workflows/release.yml`
- `.github/dependabot.yml`

Preview enrollment before applying it:

```powershell
pwsh -NoProfile -File scripts/Enable-EngineeringPipeline.ps1 `
  -TargetPath <repository> `
  -Profile powershell `
  -VerificationAdapter .engineering/ci/verify.ps1 `
  -PackagingAdapter .engineering/ci/package.ps1 `
  -AutomationRef <full-commit-sha> `
  -Json
```

Add `-Apply -AuthorizeNew` for an authorized new repository, or `-Apply -AuthorizeExisting` only when the named existing repository has explicit enrollment authority.
For a current enrollment with a requested pin or profile change, preview reports the exact changed paths. Authorized existing Apply replaces only those managed files and restores the prior bytes if any step fails.

The default `exclusive` mode owns the generic CI, manual release, and Dependabot files shown above. For a mature repository that already owns CI/CD, use verify-only coexistence instead:

```powershell
pwsh -NoProfile -File scripts/Enable-EngineeringPipeline.ps1 `
  -TargetPath <repository> `
  -WorkflowMode coexist `
  -Profile node `
  -VerificationAdapter .engineering/ci/verify.ps1 `
  -AutomationRef <full-commit-sha> `
  -Json
```

`coexist` manages only `.github/workflows/engineering-verify.yml` and `.engineering/pipeline.json`. It does not create or modify `ci.yml`, release workflows, `dependabot.yml`, deployment authority, secrets, or a packaging adapter. Apply still requires the matching explicit repository authority and a collision on the namespaced workflow fails closed.

## Local client integration

The installer previews by default, backs up exact machine integration targets before Apply, verifies read-back, and emits a hash-pinned rollback manifest. `SharedBrainRoot` is read-only input used to pin the existing steward-controlled registration writer in the global client rules.

```powershell
pwsh -NoProfile -File scripts/Install-EngineeringAutomation.ps1 `
  -SourceRoot . `
  -SharedBrainRoot <shared-brain-root> `
  -AutomationRef <published-full-commit-sha> `
  -Json
```

Review the preview, then add `-Apply`. Remote repository creation, push, release publication, secret provisioning, live trusted-runner installation, and production deployment remain separate execution gates.

## Verification

```powershell
pwsh -NoProfile -File tests/Run-EngineeringAutomationTests.ps1
pwsh -NoProfile -File tests/Run-ActionTests.ps1
pwsh -NoProfile -File tests/Run-WorkflowTests.ps1
pwsh -NoProfile -File tests/Run-InstallationTests.ps1
pwsh -NoProfile -File scripts/Test-PublicAutomation.ps1 -Path . -Json
```

`tools/Install-Actionlint.ps1` installs pinned `actionlint` 1.7.12 into a caller-selected cache and verifies its release archive SHA-256 before use.
`Test-PublicAutomation.ps1` scans tracked files plus untracked, non-ignored publication candidates. Git-ignored local caches are excluded, but force-added files remain in scope.
