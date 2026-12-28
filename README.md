# Tether

A focus companion for your Mac's menu bar. It works out what you're doing from the window in front, nudges you when you drift off, and turns what you promise in Messages into Apple Reminders.

Want to use it? [Download it here](https://tether-focus.pages.dev). This repo is the source code.

## What stays on your Mac

Tether reads the text in your active window and, if you allow it, your Messages. It does its thinking with Apple's on-device AI. Connecting Claude for longer jobs is optional and off by default. If you turn it on, what you ask, and what Claude needs to look at to do it, goes to Anthropic through your own Claude Code.

The official download also checks for updates and sends crash reports without your personal details. A copy you build yourself does neither.

## Build it

You need macOS 27, Xcode's command line tools and Apple Intelligence turned on.

```bash
scripts/build-app.sh
```

Add `--install` to copy it to Applications and open it. That replaces a Tether that's already there.

With an Apple Development certificate, macOS keeps the permissions you gave it between builds. Without one, you give them again each time.

## About this copy

This is a snapshot of the app's code. The tests, website and release tools aren't included. There's no license yet, so please ask before reusing it.
