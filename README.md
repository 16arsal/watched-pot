# Watched Pot

A watched pot never boils. A tiny macOS menu bar app that measures how much of your day you spend watching an AI coding agent run.

It watches two things: whether Claude Code or Codex is in the middle of a turn, and whether you're using the keyboard or mouse. It puts every moment of your day into one of five buckets and shows today's watching time next to a pot in the menu bar. The pot steams while an agent is running.

It's a sibling of [Midnight Oil](https://github.com/16arsal/midnight-oil): one Swift file, no dependencies, nothing leaves your Mac.

## How it decides

Agents *run*, you *work*. Every 15 seconds Watched Pot takes one sample and puts it in exactly one bucket:

| Bucket | Rule |
|---|---|
| **Watching the agent** | An agent is running, and you're either idle (no keyboard or mouse input for a minute) or in the app the agent runs in. |
| **Waiting on you** | An agent has stopped to ask you something: a permission prompt or a question you haven't answered yet. |
| **Working alongside** | An agent is running, and you've used the keyboard or mouse in the last minute in another app. |
| **Working solo** | You're at your Mac and no agent is running. |
| **Away** | Your screen is locked or asleep, or you haven't touched the keyboard or mouse for 5 minutes. A quiet stretch that reaches 5 minutes counts as Away from your last input, not just from minute 5. |

In one line: **watching is time when an agent was running and you weren't doing anything else.**

Away comes first: if you've stepped away, nothing else counts. Next comes Waiting on you, because an agent stuck on a prompt isn't running, whatever you're doing meanwhile.

The whole rule is the `classify` function at the top of [main.swift](main.swift).

### When is an agent running?

An agent is running from the moment you send a prompt until it finishes its reply. That span is one turn. Watched Pot reads the session logs that both agents already write:

- **Claude Code** (the CLI and the Claude desktop app) writes to `~/.claude/projects/**/*.jsonl`. A turn is in progress when the last entry is your prompt, a tool result, or a reply that stopped to call a tool. A finished reply, the stop summary or an interrupt ends the turn. Subagents count toward the session that started them.
- **Codex** (the CLI and the app) writes to `~/.codex/sessions/**/*.jsonl`. It marks every turn with `task_started` and `task_complete`.

If a running turn's log goes quiet for 5 minutes, it stops counting until the agent writes again. A turn that quiet has usually stopped, for example because the agent quit halfway through.

Why not just "the log was written in the last few seconds"? Agents often go quiet for a minute or more inside a turn while a build runs or the model thinks, so that rule would miss real work. It would also count old sessions as running whenever an app touches their logs, which happens when you rename or reopen a chat.

### When is an agent waiting on you?

A permission prompt doesn't show up in the log: the last entry is just the tool call the agent wants to make. So for Claude Code, Watched Pot looks at what that tool call should be doing:

- **A question for you** (`AskUserQuestion`, or a plan waiting for approval) is waiting on you as soon as it's asked.
- **Reading or editing a file** takes a moment. If one is still pending after 15 seconds, it's waiting for your approval.
- **A shell command** that's running shows up as a new process of the session's `claude` process. If none has started 5 seconds after the call, the command is waiting for your approval. That's how a 10-minute build still counts as running, while a prompt you haven't answered counts as waiting.

Anything else, such as subagents, MCP tools and web fetches, counts as running, because there's no reliable sign of a prompt. A prompt left unanswered for 30 minutes stops counting.

### "The app the agent runs in"

Watched Pot finds the running `claude` and `codex` processes and the app each one lives in: Claude, ChatGPT/Codex, or the terminal you started it from. When that app is in front, you're watching it. Watched Pot only checks which app is in front. It doesn't read window titles or screen contents, so macOS doesn't ask for any permissions.

## The menu

- **Menu bar:** a pot and today's watching time. The pot steams while an agent is running.
- **Click it** to see:
  - what's happening right now, for example "Claude Code is running · you're watching"
  - today's watching time, how long agents ran, and how long you were at your Mac
  - today's time at the Mac in each bucket, with its share. Waiting on you only shows on days it happened, and Away isn't listed (it's still kept in the history).
  - **the pot:** the last 7 days added up. It's filled from the bottom with working solo, then working alongside, then waiting on you, then watching on top. Until you've used the app for a week, it says "Since Wed" (or whichever day you installed it) instead of "Last 7 days", so days before you installed it never count as zero.
  - **Settings**, a submenu with Open at Login, Keep Mac Awake While Agents Run and, with admin access, the lid-closed option. Then Quit.

A day runs from 5 AM to 5 AM, as in Midnight Oil, so a late night counts toward the day it started.

### Keeps your Mac awake while an agent runs

While an agent is running, Watched Pot asks macOS not to go to sleep from idleness, the same request `caffeinate -i` makes, so a long turn doesn't stall because you stepped away. Your screen can still turn off and lock. When the turn ends, or the agent stops to wait on you, the request ends and your usual sleep settings take over. Closing a MacBook's lid still puts it to sleep.

It's on by default. Untick **Settings → Keep Mac Awake While Agents Run** to turn it off. To see it working, look at the Preventing Sleep column in Activity Monitor's Energy tab, or run `pmset -g assertions`.

#### Even with the lid closed (optional, beta)

No app can stop a closed lid from sleeping a MacBook, but an administrator can, with `pmset -a disablesleep 1`. Choose **Settings → Allow Awake With Lid Closed (Admin, Beta)…** and macOS asks for your password once. Watched Pot installs `/etc/sudoers.d/watched-pot`, a rule that lets your account run exactly `pmset -a disablesleep 1` and `pmset -a disablesleep 0` and nothing else. The button then becomes a toggle, **Keep Awake With Lid Closed Until Agents Finish**, which starts on.

While it's on, Watched Pot turns lid sleep off while an agent runs and back on when the turn ends or the agent waits on you. If the lid is closed by then, it puts the Mac to sleep straight away. While it holds lid sleep off it doesn't need the idle-sleep request above, so it drops it. Below 20% battery it falls back to that request, and a closed lid sleeps the Mac as usual.

It's built so sleep can't stay off by accident:

- **Quitting** turns lid sleep back on, including when the app is stopped with `kill` or Ctrl-C.
- **Force quit or a crash:** while lid sleep is off, a tiny watchdog process runs alongside the app. Within 5 seconds of the app disappearing, it turns lid sleep back on.
- **Lost access:** Watched Pot only turns lid sleep off after checking it can still turn it back on without a password. If the rule is removed while lid sleep is off, it tells you and offers **Turn Sleep Back On (Admin)…** in Settings.
- **Restart or log out** while an agent runs: lid sleep is turned back on the next time Watched Pot opens, so turn on Open at Login if you use this.

It's in beta: two steps haven't been tested on a Mac yet, putting the Mac to sleep when a turn ends with the lid already closed, and the low-battery fallback. A closed laptop running an agent in a bag can get hot. To turn the feature off for good, choose **Settings → Remove Lid-Closed Access…**: one password prompt turns lid sleep back on and deletes the rule. To do it by hand, run `sudo pmset -a disablesleep 0` and `sudo rm /etc/sudoers.d/watched-pot`. To check the setting, run `pmset -g | grep SleepDisabled`.

## Privacy

- **Nothing leaves your Mac.** The app has no network code at all, and no accounts, analytics or tracking.
- **What it reads:** how many seconds since your last keyboard or mouse input (a number only, never your keystrokes), the name of the front app, the process list (which processes are running, and the folder each `claude` process runs in), and the end of each recently written agent session log, which it scans to find where turns start and end. It keeps nothing from those logs.
- **What it writes:** one file, `~/Library/Application Support/Watched Pot/history.json`, with the seconds in each bucket for each day, plus `agents`, the seconds any agent was running. Delete it to start over. The Keep Mac Awake setting is saved in the app's own preferences.
- **No permission prompts:** it doesn't need Accessibility, Input Monitoring or Screen Recording. The optional lid-closed mode asks for an administrator password once.

## Install

### Download

1. Download **Watched-Pot.zip** from the [latest release](https://github.com/16arsal/watched-pot/releases/latest) and unzip it.
2. Move **Watched Pot.app** to your Applications folder.
3. Open it. macOS will say it can't verify the developer, because Apple hasn't notarized the app yet. Click **Done**.
4. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to Watched Pot. Confirm with your password.

You only do this once. On macOS 14 or earlier you can instead right-click the app, choose **Open**, then **Open** again.

The pot appears in your menu bar. Click it and turn on **Settings → Open at Login** to keep it running. History builds up from the first launch, and restarting the app or the Mac doesn't reset it.

### Build it yourself

Needs macOS 13 or later and the Xcode command line tools (`xcode-select --install`).

```bash
git clone https://github.com/16arsal/watched-pot.git
cd watched-pot
./build.sh
open "Watched Pot.app"
```

Move `Watched Pot.app` to your Applications folder before you turn on Open at Login. An app you build yourself opens without the security warning.

## Check what it sees

To see what it sees right now and why, run:

```bash
"/Applications/Watched Pot.app/Contents/MacOS/WatchedPot" --now
```

To print every sample as it's taken, quit the app and run it from Terminal instead:

```bash
"/Applications/Watched Pot.app/Contents/MacOS/WatchedPot" --trace
```

## Known limits

- **Idle doesn't mean absent.** Staring at a progress bar and staring out the window look the same to it. That's why five quiet minutes count as Away.
- **Waiting on you only covers Claude Code.** Codex doesn't log its approval prompts, so a Codex prompt counts as running, for up to 5 minutes. Prompts inside subagents and MCP tools count as running too.
- **Very long tool calls:** a single command that runs longer than 5 minutes without the agent writing anything stops counting after 5 minutes. When unsure, Watched Pot undercounts.
- **Same app, different session:** typing a prompt into another session in the agent's app counts as watching.
- **Claude Code installed with npm** runs as `node`, so its terminal isn't recognized as the agent's app. Its turns still count.
- It only knows about Claude Code and Codex.

## License

[MIT](LICENSE).
