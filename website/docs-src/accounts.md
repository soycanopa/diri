---
title: Accounts and usage
description: How agents sign in, keep several accounts, choose which providers show in the model picker, and follow usage limits and spend.
---
Diri has no account of its own. Each agent uses its own sign-in, and you pay its provider as you do today. If an agent already works in your terminal, it works in Diri. Accounts can also keep Diri’s own browser sign-ins, stored in Diri’s folder, without touching your CLI logins.

## Choose which providers show

Open **Settings › Providers** to see the agents available on this Mac, such as Claude Code, Codex, Antigravity and the other agents you installed. Switch a provider off to keep all of its models out of the model picker. Click a provider to see its models, search them, and switch off just the ones you don’t want to see. Switched-off providers and models stay installed and signed in; switch them back on to show them again.

## Add another account

You can keep several Claude Code, Codex, Antigravity, Grok, OpenCode, Muse Code and MiniMax Code accounts, for example one for work and one of your own.

1. Press <kbd>⌘</kbd><kbd>,</kbd> and open **Accounts**.
2. Click **Add Claude Code account**, **Add Codex account**, **Add Antigravity account**, **Add Grok account**, **Add OpenCode account**, **Add Muse Code account** or **Add MiniMax Code account**. Sign-in opens OAuth in your browser (a device code for Grok, OpenCode, Muse Code and MiniMax Code) and Diri keeps the login in its own account folder. Your CLI’s own login stays untouched.
3. Finish signing in. The account appears in the list with its email address.

The account you already had stays in the list. If a browser sign-in cannot start, Diri falls back to the agent’s own sign-in in a terminal, into the same account folder. Agents that are not listed here have one account, which you manage in the agent itself.

## Switch accounts

Click **Use** next to an account. Every chat with that agent uses it from its next message, and the conversations stay as they are. Restart an agent that is running in a terminal to be sure it uses the new account.

To take an account off the list, move the pointer over it and click **Remove**.

| The row says | What it means |
| --- | --- |
| In use | New messages go through this account. |
| Limited until… | It reached its usage limit and frees up at that time. |
| Not signed in | The sign-in wasn’t finished. |
| Sign in again | The account came from Diri 1.0 and needs a new sign-in. |

## When you reach a limit

A chat that reaches its usage limit pauses and shows when it will go on, such as **Usage limit · resumes at 14:00**. Diri continues it by itself shortly after that, even if you have closed the window or quit the app. If the provider doesn’t say when the limit ends, Diri tries again every 15 minutes.

If you have another account with room, the chat offers to switch to it.

With two accounts for the same agent, you can turn on **Switch accounts when one runs out** in **Settings › Accounts**. A session that reaches its limit then goes on with the next account that has room, and says which one it continued on.

## How much of your plan is left

Click the cost at the bottom left of the sidebar. It shows how much of each limit you have used, such as the 5-hour and weekly ones, next to today’s cost and tokens. The limits come from Claude and Codex themselves.

## What you spend

**Settings › Usage** shows cost or tokens for today, the last 7 days or the last 30. You can see which agents and models they went to, and how much of the input was cached.

> [!NOTE]
> The cost is an estimate at the price each provider charges for API use. If you pay for a subscription, it isn’t what you will be billed.

Diri counts Claude Code, Codex, Antigravity, Pi and OpenCode from the logs they keep on your Mac, so sessions you ran outside Diri are included. Sessions on remote machines are not. Prices come from a public list that Diri updates at most once a day. A model without a listed price shows **—** for the cost, and its tokens are still counted.
