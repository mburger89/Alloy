# Remote workspaces: acceptance checklist

A short run-through, from the laptop, against a real Mac (`<mini>` below) before a release that ships remote
workspaces. `<mini>` is the alias or `user@host` you use with `ssh`; `<project>` is a folder on the mini, written as a
path under its home such as `~/src/app`. Tick each box; anything that doesn't match is a bug worth an issue (attach the
log lines from step 0).

The server must be a Mac on Apple silicon with a user logged in (the daemon runs as a launchd agent in that user's GUI
session). Sign-in has to work with a key and no prompt: see [Connecting to a server](../README.md#connecting-to-a-server).
Check it first with `ssh -o BatchMode=yes <mini> true`, which must return at once without asking for anything.

## 0. Watch the logs on both Macs

Keep one Terminal window open on each Mac for the whole run:

```sh
log stream --predicate 'subsystem == "dev.alloy"' --level info
```

Aliases, paths and host names show as `<private>`; that's expected.

Some steps need the mini while the laptop can't reach it (its Wi-Fi is off, it's asleep, or the mini rebooted). Run the
mini-side commands at the mini's keyboard, over Screen Sharing from another device, or from a phone ssh client, not from
an `ssh <mini>` session on the laptop: that session dies with the laptop's network. Restart the mini-side `log stream`
after steps 3, 4 and 7 if its session ended.

## 1. Connect

- [ ] On the laptop: File > Connect to Server… (⌃⌘K), pick `<mini>`, choose `<project>` and open it.
- [ ] The window title reads `<mini>: <folder name>` and the title bar shows the host badge.
- [ ] The laptop log shows `ssh link up: host version …, protocol ok, agents true`. `agents true` means the daemon
  runs under launchd (`host.hello` reports agents available).
- [ ] On the mini, the launchd agent is loaded and running, and launchd started it:

  ```sh
  launchctl print gui/$(id -u)/dev.alloy.host
  ```

  `state = running`, a `pid`, and in its environment `XPC_SERVICE_NAME => dev.alloy.host`.
- [ ] `pgrep -fl alloy-host` on the mini lists one `alloy-host daemon` (plus one `alloy-host bridge` per open window).

## 2. Edit and save

- [ ] Open a file, type a line, save (⌘S).
- [ ] On the mini: `cat <project>/<file>` shows the new line.
- [ ] Search (⌘⇧F) for a word that is only in an unsaved edit: the open buffer's line is found.
- [ ] Stage and commit a change in the Git tab; on the mini, `git -C <project> log -1` shows the commit.
- [ ] Terminal, New Session and language servers say they come in a later update; nothing starts.
- [ ] On the laptop, nothing but ssh runs below the remote window's Alloy: `pgrep -lP <Alloy pid>` lists only `ssh`
  (find the pid with `pgrep -l Alloy`; the remote window is the newest one).

## 3. Sleep and wake

- [ ] With an unsaved edit open, sleep the laptop for 5 minutes, then wake it.
- [ ] The window reconnects by itself within a few seconds: the banner goes away and the edit is still there.
- [ ] Save works again.

## 4. Network off and on

- [ ] Turn Wi-Fi off. Within a few seconds the banner says `Reconnecting to <mini>…` with Retry now, and the editor is
  read-only (typing does nothing, save is refused, the composer keeps its draft but Send is off).
- [ ] While it's off, change the open file on the mini (`echo change >> <project>/<file>`), from the mini itself (see
  step 0).
- [ ] Turn Wi-Fi on. The window recovers on its own; the outside change is merged into the buffer (or a notice says
  the two overlap) and nothing is overwritten.

## 5. Takeover

Takeover needs a second client: a second Mac, or a second macOS user account on the laptop (each user's Alloy has its
own client ID). Either way it must sign in as the same user on the mini (the same `<mini>` alias or `user@host`): a
different mini user has its own daemon and its own copy of the project's state, so nothing is taken over. A second
Alloy window on the same Mac and account attaches as the same client: it opens the project too, and neither window
shows a takeover notice.

- [ ] Open the same `<project>` from the second Mac (or the second user account), File > Connect to Server….
- [ ] The first window goes read-only with `This project is open on <other Mac>` and Reopen here.
- [ ] Nothing the first window does reaches the mini (try saving: it's refused).
- [ ] Reopen here takes it back; the other window now shows the notice.

## 6. Stop Server

- [ ] File > Stop Server, confirm. The banner says the server on `<mini>` is stopped.
- [ ] On the mini: `pgrep -l alloy-host; echo "exit $?"` prints only `exit 1` (no process is left; pgrep exits 1 when
  nothing matches), and `ls ~/Library/LaunchAgents/dev.alloy.host.plist` says there is no such file.
- [ ] Still on the mini, `launchctl print gui/$(id -u)/dev.alloy.host` may still list the service until you log out. That
  is expected: the daemon exited and deleted its plist, but launchd keeps the job loaded, with `state = not running`
  (and a `last exit code` of 0), until the GUI session ends. It must not say `state = running`.
- [ ] Log out of the mini and log back in: `pgrep -l alloy-host; echo "exit $?"` still prints only `exit 1` (Stop Server
  stays stopped), and `launchctl print gui/$(id -u)/dev.alloy.host` now says the service isn't found.
- [ ] Click Reconnect (or connect again): the daemon starts again under launchd (check step 1's `launchctl print`).

## 7. Reboot

- [ ] With the server running (after step 6's reconnect), reboot the mini and log in.
- [ ] Without connecting from the laptop, `pgrep -fl alloy-host` on the mini lists `alloy-host daemon`: launchd
  started it at login (`launchctl print gui/$(id -u)/dev.alloy.host` shows it running).
- [ ] Connect from the laptop: it opens without reinstalling (the laptop log says the version is already on the server).

## Clean up

To remove everything from the mini afterwards: Stop Server, then `rm -rf ~/.alloy/host` on the mini.
