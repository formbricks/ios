# Releasing the iOS SDK

Swift Package Manager installs the SDK straight from a git tag in this repo. There is no registry
upload: **publishing the GitHub release creates the tag, and the tag is the release.** Consumers can
resolve it the moment it exists.

The shared SDK QA and release runbook lives in Notion: https://app.notion.com/p/419e5de84a5881cd8091c30193db8607

## Accepted exception: QA must pass before you publish

The other SDKs build and publish inside their release workflow. iOS has nothing to gate, because the
tag goes public as soon as you publish the release, and tags are never deleted. So nothing automated
stops an untested release here.

**Run the manual QA first and only publish once it passes:**

1. In Actions, open the E2E workflow and choose **Run workflow** on `main`.
2. Set `server_version` to the Formbricks server image you are releasing against (for example
   `6.3.0-rc.1`), or leave it as `latest`.
3. Wait for the run to go green.

## Refresh the bundled SDK Core

The SDK ships a copy of SDK Core that runs whenever it can't download one (offline, a server from
before 6.3, a copy that fails its check). Before a release, refresh it from Cloud's manifest and commit
both files it writes:

```sh
# <sha>: the formbricks/formbricks commit that built this SDK Core (full 40 characters)
scripts/update-bundled-sdk-core.sh --commit <sha>   # add another server's https://.../js/sdk/mobile.json to use it
```

It refuses a file whose SHA-256 doesn't match the manifest, and a commit whose
`packages/sdk-core/mobile-build.json` records another version or SHA-256. CI checks the committed file
against its recorded hash and commit.

## Bump the SDK version

The SDK sends its version to SDK Core (`start.sdkVersion`), and the Loader forgets a bad SDK Core hash
when that version changes. It can't come from the tag at build time, so it is a constant: before you
publish, set `sdkVersion` in `Sources/FormbricksSDK/SdkCore/SdkCoreStartMessage.swift` to the release's
`MAJOR.MINOR.PATCH` (`2.4.0` for both `2.4.0-rc.1` and `2.4.0`) and merge that to `main`. A new version
also needs its `start` fixture in the monorepo (`packages/sdk-core/src/tests/shell-starts/`). Check it
against the tag you are about to create:

```sh
bash scripts/release/check-sdk-version.sh 2.4.0
```

The release workflow runs the same check, but only after the tag is public, so run it first.

## Publish

1. Draft a new release in GitHub Releases on `main`.
2. Create the tag in the form `MAJOR.MINOR.PATCH`, for example `2.4.0`.
   - **No `v` prefix.** The release workflow fails on `v2.4.0`.
   - Prereleases are allowed and ship as SPM prerelease tags: `2.4.0-rc.1`. Tick
     **Set as a pre-release** for them, and only for them: the release workflow fails when the
     checkbox and the tag disagree. SPM only picks a prerelease when the consumer asks for it
     (for example `.package(url:exact: "2.4.0-rc.1")`).
3. Generate the release notes. They are built from the semantic PR titles and are the changelog.
4. Publish.

`Package.swift` carries no version: the tag is the version. The only version in the code is the
`sdkVersion` constant above.

## What the release workflow does

`.github/workflows/release.yml` runs on `release: published` and only verifies. Both jobs check out
the tag commit, so the scripts that run are the ones that shipped with the release.

| Job            | Checks                                                                                                                              |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| `validate-tag` | The tag is plain SemVer 2.0.0, and the release is marked as a pre-release exactly when the tag has a prerelease suffix (`scripts/release/validate-tag.sh`). The tag's `MAJOR.MINOR.PATCH` equals `SdkCoreStartMessage.sdkVersion` (`scripts/release/check-sdk-version.sh`). |
| `verify`       | `git ls-remote` sees the tag (polled for up to 10 minutes), then a scratch package resolves exactly that version through SwiftPM (`scripts/release/verify-spm-release.sh`). |

## When the run fails

- **`validate-tag` failed on the tag name.** The badly named tag is already public. Do not delete it. Publish a new
  release with a correct tag (bump the patch version if needed) after QA.
- **`validate-tag` failed on the SDK version.** The release shipped with a stale `sdkVersion`. Bump it
  on `main` and publish a new patch release after QA.
- **`validate-tag` failed on the pre-release flag only.** The tag is fine; correct the
  **Set as a pre-release** checkbox on the release. A re-run replays the original event and fails
  again, so `verify` never ran: run it locally with
  `bash scripts/release/verify-spm-release.sh https://github.com/formbricks/ios.git <tag>`.
- **`verify` failed.** Read the log. A timeout on `git ls-remote` is usually transient: use
  **Re-run failed jobs**, which is always safe. A SwiftPM resolution error means the tagged commit is
  not a valid package; fix it on `main` and publish a new patch release.

## Testing the scripts

CI runs these in the `unit-tests` job, through `make script-tests`. To run only the release scripts:

```sh
bash scripts/release/test-validate-tag.sh
bash scripts/release/test-check-sdk-version.sh
bash scripts/release/test-verify-spm-release.sh   # needs git and a Swift toolchain
```
