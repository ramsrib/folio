# Security

Please report a security problem privately, not in a public issue: open the
repository's **Security** tab and choose **Report a vulnerability**
(<https://github.com/ramsrib/folio/security/advisories/new>).

Say what you found, how to reproduce it, and which release of Folio you
installed (`brew info --cask folio` shows it). You'll get a reply there; a fix
ships in a new release, and the advisory is published once it is out.

Only the latest release is supported.

## Verifying a download

Releases are built, signed and notarized by this repository's release
workflow, and cannot be changed once published. GitHub can check that a file
you downloaded is the one it published:

```sh
gh release verify-asset vX.Y.Z Folio-vX.Y.Z-arm64.dmg -R ramsrib/folio
```
