# Run Gemini CLI in parallel

> Run several Gemini CLI sessions side by side in Diri, in terminals. How to install it, start it, and see when one needs you.

Gemini CLI runs in a terminal in Diri, with its own interface. Diri starts the `gemini` you installed and uses the account you signed in to.

Gemini CLI runs in a terminal. Diri recognises it there and shows whether it is working, done or waiting for you.

| | |
| --- | --- |
| Chat in Diri | No. Run it in a terminal |
| Command Diri looks for | `gemini` |
| Status in a terminal | Working, done, and when it needs you |
| Can start other agents | No. Another agent can start a terminal for you and run it there |
| Remote machines | Terminals only |

## Set up

1. Install Gemini CLI (it needs Node.js):

```sh
npm install -g @google/gemini-cli
```

2. Run `gemini` and pick one of the sign-in methods it offers.
3. [Install Diri](/docs/install/) if you haven’t.

Diri finds Gemini CLI by itself. There is nothing to turn on.

## Start Gemini CLI

### In a terminal

Open a terminal with <kbd>⌘</kbd><kbd>J</kbd> and type `gemini`. Diri recognises Gemini CLI and shows its status in the sidebar.

## Questions

### Does Diri need its own Gemini CLI account?

No. Gemini CLI uses its own sign-in, and you pay for it as you do today. Diri has no account of its own.

### What happens when I quit Diri?

Gemini CLI keeps working. Open Diri again and the session is where you left it.

### Can I run several at once?

Yes. Start as many sessions as you like. Give each its own worktree when they change the same project, so they don’t edit the same files. See [Changes and branches](/docs/worktrees/).

### Can Gemini CLI run on another machine?

In a terminal, yes, on any machine you can reach over SSH with Gemini CLI installed. See [Remote hosts](/docs/remote-hosts/).

## Other agents

[Claude Code](/agents/claude-code/) · [Codex](/agents/codex/) · [Cursor](/agents/cursor/) · [Antigravity](/agents/antigravity/) · [OpenCode](/agents/opencode/) · [Copilot CLI](/agents/copilot/) · [Pi](/agents/pi/) · [Amp](/agents/amp/) · [All agents](/agents/)
