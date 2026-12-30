# Lid Agent

A tiny macOS menu bar app that keeps your Mac awake while an AI agent is working, even with the lid closed on battery. When the agent finishes, it puts your sleep settings back and quits.

- **Automatic:** starts when an agent starts working, and quits about 30 seconds after it finishes.
- **Easy to check:** a green light on the menu bar icon means your Mac is being kept awake. Orange means Lid Agent needs your password, so open the menu.
- **Tells you when it's stuck:** a chime plays as soon as an agent needs your permission, and for nothing else.
- **Stays unlocked:** the screen stays on and doesn't lock by itself while an agent works. If you lock the Mac yourself, it stays locked and the agent keeps going.
- **Low power:** on battery it uses Low Power Mode and moves the agent to the efficiency cores. You can turn this off in the menu.
- **Nothing left running:** no background service, login item, analytics or updater.
- **Back to normal afterwards:** sleep, screen locking, power mode and the agent's speed all return to how they were.
- **Safe exits:** stops at 20% battery or when the Mac gets critically hot. After a crash, the next launch restores your settings.

It finds the agents on your Mac by itself, including ones you install later. They are listed in [credit.md](credit.md).

## Requirements

macOS 12 or later, on Apple silicon or Intel.

It has only run on one Mac so far, an M5 MacBook with macOS 27.2. The Intel version passes the same tests there through Rosetta, and the code is checked against macOS 12, but nobody has tried it on a real Intel Mac or an older macOS yet.

## Install

1. Download `Lid.Agent.dmg` from Releases, open it, and drag Lid Agent into Applications. You can also open it straight from the disk image and click **Move to Applications**.
2. Open it. The app isn't notarized, so macOS blocks it the first time. On macOS 15 or later, go to **System Settings > Privacy & Security** and click **Open Anyway**. On older versions, right-click the app and choose **Open**.
3. Click **Set Up Lid Agent** and enter your password. Macs without a battery don't ask for one.
4. If you use Codex or the ChatGPT app, trust the new hooks once: type `/hooks` in Codex, or open **Settings > Hooks** in the app. Codex ignores them until you do.

To update, do the same with the new version. Your settings stay.

A macOS update needs nothing from you. If one removes the password rule below, Lid Agent asks for your password once, the next time an agent starts, and puts it back.

Setup does three things:

- adds hooks to each agent's settings file, after saving a backup
- links the `lidagent` command into `/usr/local/bin` or `~/.local/bin`
- adds `/etc/sudoers.d/lidagent`, which lets your account run a few exact `pmset` commands without a password: `disablesleep`, `powernap`, `proximitywake` and the power mode setting

## Commands

```
lidagent run -- <command>    keep the Mac awake while a command runs
lidagent status              what it is doing now
lidagent restore             put the original power settings back and quit
lidagent uninstall           remove the hooks, the sudoers file and the command
```

For any other tool, use `lidagent start --id NAME` and `lidagent done --id NAME`.

## Good to know

- Don't put a working Mac in a bag with the lid closed. It can get hot.
- After a power cut or kernel panic while it is working, sleep stays off until you open Lid Agent, run `lidagent restore`, or run `sudo pmset -a disablesleep 0`.
- With Efficiency Mode off, Low Power Mode is turned off while an agent works on battery, then restored.
- While an agent works, anyone at your Mac can use it, so lock it yourself with Control-Command-Q before you walk away.
- With the lid closed the screen is off, so macOS locks as set in **System Settings > Lock Screen**. The agent keeps going.
- Antigravity doesn't tell other apps when it needs permission, so it can't chime.
- Hooks you delete by hand stay deleted. Run `lidagent setup` to add them again.
- If you press Esc in Gemini CLI while a tool is running, it doesn't tell Lid Agent. The Mac then stays awake until the next answer ends or you quit Gemini CLI.
- Chats that run on a company's servers don't need your Mac awake, so they don't start Lid Agent.
- After first use, `pmset -g custom` may list an extra `SleepServices` line. macOS adds it when Power Nap changes.
- Closed-lid use has been tested on battery, but not yet while plugged in.

## Build

Needs only the Xcode Command Line Tools:

```
./build-dmg.sh
python3 Tests/run.py
```

`TEST_ARCH=x86_64` runs the tests on the Intel version, and `TEST_FLAGS=-sanitize=address` looks for memory errors.

The tests use a stand-in for `pmset` and change no system settings. Quit an installed Lid Agent first with `lidagent restore`.

## License

[MIT](LICENSE)
