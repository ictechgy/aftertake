# Security Policy

## Reporting a Vulnerability

Please do **not** open a public GitHub issue for security vulnerabilities.

Instead, report suspected vulnerabilities privately using GitHub Security Advisories on this repository:

- **Security → Advisories → Report a vulnerability** on `https://github.com/ictechgy/aftertake/security/advisories`

Please include:
- The AfterTake version and build number (Help → Terms & Notices)
- Operating system version (macOS or Windows) and hardware architecture
- Clear reproduction steps or a minimal synthetic example (never attach copyrighted audio or private credentials)

We will acknowledge reports and work on a fix before public disclosure.

## Supported Versions & Release Integrity

Only the latest published release (`v0.1.0` and newer) receives security updates.

- **macOS:** Release DMGs are Developer ID signed, Apple notarized, and Sparkle EdDSA verified.
- **Windows:** Code-signing policy, provider setup, and Authenticode verification steps are documented in [windows/SIGNING.md](windows/SIGNING.md).
