# Credit

- **SLVX-1**: idea, specification, artwork, and testing on a real Mac.
- **Claude (Opus 5.6) by Anthropic**, working in Claude Code: wrote the code, tests, build script and documentation.

## Supported agents

These start and stop Lid Agent automatically through their hooks:

- **Claude Code**
- **Codex**, in the terminal and in the ChatGPT app, version 0.114 or later. You have to trust the hooks once.
- **Gemini CLI**
- **Antigravity**, the app and the `agy` command. Google's Gemini app for Mac includes `agy`, but whether the app itself runs these hooks is not confirmed.

Anything else works through `lidagent run` or `lidagent start`.

Only Claude Code has been tested with the real program. The others were tested with the messages their documentation describes.

## Trademarks

Claude is a trademark of Anthropic. ChatGPT and Codex are trademarks of OpenAI. Gemini and Antigravity are trademarks of Google. Mac, macOS and the Apple logo are trademarks of Apple. The menu bar icons show these companies' logos only to say which agent is working. Lid Agent is an independent project and is not affiliated with or endorsed by any of them. The MIT license covers the code, not these names or logos.
