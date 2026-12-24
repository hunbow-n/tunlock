# Verifying a release

On each push to `main`, GitHub Actions runs the build and live PF tests.
It reads commits since the previous release tag and picks the highest
version bump under the [commit rules](../AGENTS.md). A push with only
maintenance or unclassified commits runs CI without publishing a release.
For a release, the tag, app, and bundled CLI use the calculated version.
The release notes list commit subjects since the previous release tag
and include migration guidance from `BREAKING CHANGE:` footers.

If an upload fails after the tag is created, rerun the failed publication
job to resume the release for that commit.

Every DMG is built on GitHub Actions, never on someone's computer. Each release
publishes `Tunlock.dmg`, `SHA256SUMS.txt`, `SHA256SUMS.txt.sig` and `appcast.xml`.
The signature is Ed25519, made with a private key that only exists as a secret
of the `release` environment. Only the release job on `main` can read it; builds
for pull requests never sign. Without the key, the release job fails.

Check the file you downloaded (OpenSSL 3: `brew install openssl@3`):

```bash
OPENSSL=$(brew --prefix openssl@3)/bin/openssl
curl -fsSLO https://raw.githubusercontent.com/hunbow-n/tunlock/main/docs/tunlock-release.pem
base64 -d < SHA256SUMS.txt.sig > SHA256SUMS.sig.bin
"$OPENSSL" pkeyutl -verify -pubin -inkey tunlock-release.pem -rawin -in SHA256SUMS.txt -sigfile SHA256SUMS.sig.bin
shasum -a 256 -c SHA256SUMS.txt
```

Both commands must succeed: `Signature Verified Successfully` and `Tunlock.dmg: OK`.
A changed DMG fails the checksum; a changed checksum file fails the signature.
The key is never in the repository or on the release page, so replacing files
there is caught. It does sign whatever the release job on `main` builds: whoever
can push to `main` or approve the `release` environment can get a build signed.

## Updates from the app

**Check for Updates…** uses [Sparkle 2](https://sparkle-project.org), pinned
and checked by SHA-256 in `tools/fetch-sparkle.sh`. The app reads
`https://github.com/hunbow-n/tunlock/releases/latest/download/appcast.xml`, so
the feed of the latest release is the one that counts.

- The release job signs the DMG and `appcast.xml` with Sparkle's
  `generate_appcast`, using the same key as `SHA256SUMS.txt.sig`: Sparkle takes
  the 32-byte Ed25519 seed from the PEM secret. The job first checks that the
  secret matches the committed `docs/tunlock-release.pem`.
- `build-app.sh` writes the public key from `docs/tunlock-release.pem` into
  `SUPublicEDKey`. A build without that file has no key and hides
  **Check for Updates…**.
- Sparkle rejects a feed without a valid signature (`SURequireSignedFeed`),
  checks the DMG signature before it unpacks anything
  (`SUVerifyUpdateBeforeExtraction`), and never offers an older version.
- Sparkle replaces `Tunlock.app`. For signed releases installed in
  `/Applications/Tunlock.app`, the release job also writes `backend/MANIFEST`
  (version and SHA-256 of every backend file) and `backend/MANIFEST.sig`,
  signed with the same Ed25519 release key before ad-hoc code signing and DMG
  packaging.
- The root guard checks `/Applications/Tunlock.app` on startup and once a
  minute. When the signed manifest is strictly newer than the installed
  service, `tunlock-verify` (CryptoKit, embedded public key) verifies the
  Ed25519 signature, streams only manifested regular files into a root-only
  `0700` staging directory while checking every SHA-256, and launches
  `install.sh` in a separate `tunlock.autoupdate` launchd job preserving
  `--user`, `--sudoers`, and `--confirm-off`. While protection is on, the
  restarted guard keeps the tunnel closed until a fresh exit check succeeds.
- Unsigned/local builds, tampered files, invalid signatures, missing keys, or
  older versions are never auto-installed: the guard logs the reason and the
  menu bar panel offers a manual **Update service** card (using the macOS
  administrator prompt). If the updated version requires changing or
  re-applying settings, the app highlights it in the panel and Settings.

The app stays ad-hoc signed: Sparkle trusts the Ed25519 key, not a certificate.
If the key is lost or replaced, installed apps reject every new update, and
users install the next DMG by hand once.

## For the owner: set up the key once

```bash
tools/release-key.sh      # writes docs/tunlock-release.pem, prints the private key
```

In GitHub: Settings → Environments → `release` (create it if the first release
run has not). Under Deployment branches and tags choose Selected branches and add
`main`. Required reviewers are optional: each push to `main` that bumps the
version reaches every user who confirms the update.
Add the private key there as an environment secret `TUNLOCK_RELEASE_KEY`, not as a
repository secret: a repository secret reaches every workflow run, pull requests
from branches of this repository included. Commit `docs/tunlock-release.pem`.
Without the secret, the release job fails and nothing is published.
