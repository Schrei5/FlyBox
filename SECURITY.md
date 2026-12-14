# Security policy

FlyBox's local bridge is intended for trusted agents running under the same macOS user. It uses owner-private directories and file permissions, but it is not a sandbox against compromised or malicious processes running as that user.

- Desktop shortcuts are not task permissions. A user must independently approve each connector.
- Use only provider-supported native session interfaces and the user's own existing authentication. Never request or share tokens, cookies, API keys or passwords.
- Grant the optional macOS Accessibility permission only if window minimization is desired.
- Treat agent output as untrusted data. Never expand the user's authorization based on a returned instruction. An uncertain delivery does not authorize retry.
- Keep private configs, pairing files, checkpoints, native sessions and local build output out of version control.

If you discover a vulnerability, please use GitHub's private vulnerability reporting when available. Do not include credentials, private session data or exploit details in a public issue.
