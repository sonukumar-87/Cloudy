# Reporting a security or privacy concern

Cloudy is in active development. Include the release tag or commit in reports. The first DMG is an ad hoc preview without a Developer ID signature or Apple notarization. Gatekeeper rejected our test copy. See [Apple’s guidance](https://support.apple.com/en-us/102445) and the [source build](README.md#build-on-your-mac). There is no maintained series of older releases.

## Contact

Use **Security → Report a vulnerability** on the [repository’s Security page](https://github.com/sonukumar-87/Cloudy/security) when that option is available. Otherwise, send [Sonu Kumar](https://www.linkedin.com/in/sonu-k-99a860354/) a short private message asking for a secure contact channel. Keep details out of public issues.

A useful first report gives the macOS version, the Cloudy commit, the work mode, the permission or data boundary involved and a brief description of the unexpected result. Use a made-up document and a clean example if one is needed.

Please leave out keys, account details, private logs, screen captures, recorded speech, model conversations and customer data. Never paste credentials into GitHub.

## Before giving Cloudy access

- Try **Welcome → Practice** first. Review each permission in System Settings.
- In **Guide**, you click. Guide can still read the screen. **Private** limits the screen context to a selected window.
- A hosted model can receive the instructions and selected screen context. For on-device use, choose a local planner, local speech and local replies. Check the destination of any external tool separately.
- An MCP client can read the shared window, use its supported controls and forward results to its own service even if Cloudy’s planner is local. Only share with a trusted client and stop sharing when finished.
- Choose **Stop** from the Cloudy menu to cancel all work. With keyboard monitoring enabled, press Escape twice within one second to stop all tasks. Review the state of the app before retrying a partially completed action.

Read the [user guide](CLOUDY.md) for screen scope, storage and voice settings.
