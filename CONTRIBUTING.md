# Contributing

1. Fork or clone the repository and make changes in a separate branch.
2. Keep the native desktop switcher lightweight; do not replace provider workspaces.
3. For a connector change, describe the actual native interface, scope, approval behavior, session/project receipts and duplicate-delivery handling.
4. Run the isolated tests listed in [README.md](README.md). Distinguish mock evidence from live provider testing. Use disposable workspaces for any live tests.
5. Submit a focused pull request with relevant test results. Do not commit user data, private configs, credentials, native sessions, built `.app` bundles, local logs or screenshots containing personal information.
