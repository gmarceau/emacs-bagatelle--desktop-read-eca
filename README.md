# bagatelle--desktop-read-eca

A *bagatelle* is a short, light piece of music, often a variation on
someone else's tune. This repo is one: my own tuning of, and glue between,
the tools in its name, [desktop.el](https://www.gnu.org/software/emacs/manual/html_node/emacs/Saving-Emacs-Sessions.html)
(built into Emacs) and [ECA](https://github.com/editor-code-assistant/eca-emacs),
the Editor Code Assistant. It is not the official repo of either one, and it
does not re-implement them. The part after `--` names the tools it touches.

## The tools

- **[desktop.el](https://www.gnu.org/software/emacs/manual/html_node/emacs/Saving-Emacs-Sessions.html)**
  is built into Emacs. `desktop-save` writes down which buffers are open
  (their files, modes and positions) and how the frames and windows are
  laid out, in a file named `.emacs.desktop`. `M-x desktop-read` reads that
  file and puts it all back. `desktop-save-mode` does both for you: it
  saves when Emacs exits and reads when Emacs starts.
- **[ECA](https://eca.dev)**, the Editor Code Assistant, is an AI coding
  assistant. A server process talks to the language model and runs its
  tools; [eca-emacs](https://github.com/editor-code-assistant/eca-emacs)
  is the Emacs client. You get one ECA session per workspace (a project
  directory), and each chat is an Emacs buffer. The server keeps every
  chat, so a chat can be reopened later by its id.

## What this tunes

When Emacs crashes or is force-quit, `kill-emacs-hook` never runs, so
nothing gets saved at exit. And desktop.el knows nothing about ECA: it
does not bring chat buffers back. This package saves while Emacs runs, and
makes one command restore both.

- **A snapshot of the open chats.** It writes the open ECA chats, per
  workspace, to `~/.emacs.d/eca-open-chats.eld` every 60 s and whenever an
  ECA session starts or stops. It writes nothing when no chat is open, and
  nothing when the list has not changed. The first write of a new Emacs
  moves the earlier file to `eca-open-chats.prev.eld`, so opening one chat
  before restoring does not lose the full list.
- **`M-x desktop-read` reopens the chats too.** After desktop.el has
  restored the layout, the package starts each workspace's ECA session and
  reopens its chats, one by one, in the background. A message reports each
  workspace as its chats come back. A workspace whose directory is gone is
  skipped.
- **The layout is saved on a timer.** It saves the desktop every 30 minutes
  and at quit, to `~/.emacs.d/.emacs.desktop`. The save never asks a
  question, because a question from a timer would block Emacs.
- **Nothing comes back at startup.** `desktop-save-mode` stays off, and the
  restore never runs by itself: a chat that was in the middle of a tool
  call when Emacs died could jam the new Emacs too. You decide when to run
  `M-x desktop-read`.

## Requirements

- Emacs 28.1 or later.
- The `eca` package, from MELPA. The Install block below installs it.

## Install

This is the block from my own config:

```elisp
;; ECA, the Editor Code Assistant (from MELPA).
(use-package eca
  :ensure t
  :defer t)

;; Save the layout (desktop.el, every 30 minutes and at quit) and the open
;; ECA chats while Emacs runs; M-x desktop-read brings both back after a
;; crash.  Loading the package sets it all up, so load it at startup.
(use-package bagatelle--desktop-read-eca
  :vc (:url "https://github.com/gmarceau/emacs-bagatelle--desktop-read-eca"
       :rev :newest)
  :demand t)
```

Loading the file sets everything up: there is no mode to turn on. Keep
`:demand t` so the saving starts with Emacs.

## Commands and keys

| Command | What it does |
| --- | --- |
| `M-x desktop-read` | Restore the layout, then the ECA chats |
| `M-x gm/bagatelle-eca-restore-open-chats` | Reopen only the ECA chats |
| `M-x gm/bagatelle-eca-restore-snapshot` | Write the chat list now |
| `M-x gm/bagatelle-eca-restore-save-desktop` | Save the desktop now |

No keys are bound: I run these with `M-x`.

## Settings

All are in `M-x customize-group RET gm/bagatelle-eca-restore`. Set them
before the file loads (for example with use-package's `:custom`), because
the timers start at load time.

| Option | Default | Meaning |
| --- | --- | --- |
| `gm/bagatelle-eca-restore-desktop-autosave` | `t` | Save the desktop at all. Set to `nil` if you have your own desktop.el set-up |
| `gm/bagatelle-eca-restore-desktop-interval` | `1800` | Seconds between desktop saves; `nil` for only at quit |
| `gm/bagatelle-eca-restore-desktop-dir` | `user-emacs-directory` | Where the desktop is saved. `M-x desktop-read` finds it by itself only in a directory listed in `desktop-path` |
| `gm/bagatelle-eca-restore-interval` | `60` | Seconds between chat-list snapshots |
| `gm/bagatelle-eca-restore-file` | `eca-open-chats.eld` | The chat list |
| `gm/bagatelle-eca-restore-previous-file` | `eca-open-chats.prev.eld` | The earlier Emacs's chat list |

## Left to your own config

- **Restoring.** Run `M-x desktop-read` yourself after a restart. The
  package does not turn on `desktop-save-mode`.
- **Restore soon.** The desktop save always overwrites the file without
  asking. If you wait longer than one interval (30 minutes) after
  restarting, the new session's layout replaces the old one. (The chat list
  does not have this problem; see above.)
- **Your own desktop.el set-up.** If you already save the desktop another
  way, set `gm/bagatelle-eca-restore-desktop-autosave` to `nil`. The chats
  still come back whenever `desktop-read` runs, through
  `desktop-after-read-hook`.

## How it uses ECA

Reopening a chat calls some of ECA's internal functions
(`eca-chat--begin-opening`, `eca-chat--handle-open-response`, and others).
They can change in a new ECA release. If the restore breaks after an ECA
update, please open an issue.

## Tests

```sh
emacs -Q --batch -L . -l bagatelle--desktop-read-eca-test.el -f ert-run-tests-batch-and-exit
```

There are 8 tests. ECA is stubbed, so they do not need it installed.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
